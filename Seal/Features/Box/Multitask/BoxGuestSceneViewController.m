// Adapted from LiveContainer upstream AppSceneViewController.m (AGPL-3.0).
#import "BoxGuestSceneViewController.h"
#import "../Runtime/BoxUtils.h"
#import "../Runtime/BoxRuntimeBootstrap.h"
#include <signal.h>
void BoxUIKitFixesInit(void);
#include <unistd.h>
#include <fcntl.h>
#include <sys/file.h>

@interface BoxGuestSceneViewController ()
@property(nonatomic) UIWindowScene *hostScene;
@property(nonatomic) NSString *sceneID;
@property(nonatomic) NSExtension *extension;
@property(nonatomic) NSUUID *identifier;
@property(nonatomic) BOOL isAppTerminationCleanUpCalled;
@property(nonatomic) BOOL terminationRequested;
@property(nonatomic) BOOL extensionExited;
@property(nonatomic) BOOL sceneReady;
@property(nonatomic) BOOL sceneResourcesInvalidated;
@property(nonatomic) UIView *contentView;
@property(nonatomic) UIButton *homeButton;
@property(nonatomic) _UIScenePresenter *presenter;
@property(nonatomic) _UISceneHostingController *hostingController API_AVAILABLE(ios(17.0));
@property(nonatomic) int resizeDebounceToken;
@property(nonatomic, weak) UIWindowScene *registeredDiffScene;
@end


// box.log writer shared shape (mirrors Swift BoxLog): flock-serialized
// append across host/extension/guest processes, redacted the same way
// (absolute paths collapse to their last component, emails masked,
// single line truncated) so a shared log never leaks sandbox paths or
// account identifiers regardless of which process wrote the line.
static NSString *BoxRedactedLogLine(NSString *line) {
    NSString *text = line ?: @"";
    NSString *home = NSHomeDirectory();
    if (home.length) {
        text = [text stringByReplacingOccurrencesOfString:home withString:@"~"];
    }
    NSRegularExpression *pathRegex = [NSRegularExpression
        regularExpressionWithPattern:@"(?:/[A-Za-z0-9._~%+-]+){3,}" options:0 error:nil];
    if (pathRegex) {
        NSMutableString *result = [NSMutableString string];
        NSUInteger cursor = 0;
        for (NSTextCheckingResult *match in
             [pathRegex matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
            [result appendString:[text substringWithRange:NSMakeRange(cursor, match.range.location - cursor)]];
            NSString *last = [[text substringWithRange:match.range]
                componentsSeparatedByString:@"/"].lastObject ?: @"";
            [result appendFormat:@"…/%@", last];
            cursor = NSMaxRange(match.range);
        }
        [result appendString:[text substringFromIndex:cursor]];
        text = result;
    }
    NSRegularExpression *emailRegex = [NSRegularExpression
        regularExpressionWithPattern:@"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}"
                             options:0 error:nil];
    if (emailRegex) {
        text = [emailRegex stringByReplacingMatchesInString:text options:0
                                                      range:NSMakeRange(0, text.length)
                                               withTemplate:@"<email>"];
    }
    if (text.length > 2000) {
        text = [[text substringToIndex:2000] stringByAppendingString:@"…<truncated>"];
    }
    return text;
}

static void BoxAppendLogLine(NSString *path, NSString *entry) {
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    flock(fd, LOCK_EX);
    NSData *data = [BoxRedactedLogLine(entry) dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *bytes = data.bytes;
    NSUInteger remaining = data.length;
    while (remaining > 0) {
        ssize_t written = write(fd, bytes, remaining);
        if (written <= 0) break;
        bytes += written;
        remaining -= (NSUInteger)written;
    }
    fsync(fd);
    flock(fd, LOCK_UN);
    close(fd);
}

@implementation BoxGuestSceneViewController

+ (void)boxLog:(NSString *)line {
    // Serialized: extension callbacks, termination and layout can log
    // from different queues; interleaved file writes corrupt lines.
    static NSLock *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSLock new]; });
    [lock lock];
    NSString *dir = BoxStorageRootPath();
    if (!dir) { [lock unlock]; return; }
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"box.log"];
    BoxAppendLogLine(path, [NSString stringWithFormat:@"%@ pid=%d %@\n",
                            NSDate.date, getpid(), line]);
    [lock unlock];
}

+ (void)probeExtensionContainerWithIdentifier:(NSString *)extensionID
                                   completion:(void (^)(BOOL spawned))completion {
    NSError *error = nil;
    NSExtension *extension = [NSExtension extensionWithIdentifier:extensionID error:&error];
    if (error || !extension) {
        [BoxGuestSceneViewController boxLog:[NSString stringWithFormat:@"extension probe: lookup failed: %@", error]];
        if (completion) completion(NO);
        return;
    }
    extension.preferredLanguages = @[];
    __block NSUUID *requestID = nil;
    // The extension entry rejects the empty request and exits; the
    // container remains. Give it time to spawn (creating its
    // container), then cancel whatever is left.
    [extension beginExtensionRequestWithInputItems:@[] completion:^(NSUUID *identifier) {
        requestID = identifier;
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (requestID) {
            [extension cancelExtensionRequestWithIdentifier:requestID];
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (completion) completion(YES);
        });
    });
}

- (instancetype)initWithAppID:(NSString *)appID
                  containerID:(NSString *)containerID
                     rootPath:(NSString *)rootPath
                     delegate:(id<BoxGuestSceneViewControllerDelegate>)delegate {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    self.delegate = delegate;
    self.appID = appID;
    self.containerID = containerID;
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        BoxUIKitFixesInit();
    });

    NSError *error = nil;
    NSString *extensionID = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".BoxLiveProcess"];
    _extension = [NSExtension extensionWithIdentifier:extensionID error:&error];
    if (error || !_extension) {
        [BoxGuestSceneViewController boxLog:[NSString stringWithFormat:@"extension %@ lookup failed: %@", extensionID, error]];
        // No delegate callback here: init has not returned yet, so the
        // manager cannot match this controller by identity. Returning
        // nil is the failure signal.
        return nil;
    }
    _extension.preferredLanguages = @[];

    // Three narrow bookmarks (LiveContainer shape), never the whole
    // BoxV2 root: one guest must not be granted every other guest's
    // bundle and data. Guest bundle dir + this container's dir + the
    // log file. In App Group mode the group entitlement itself still
    // reaches the whole group container (bookmarks are then a second,
    // narrower grant); in escape mode these bookmarks are the only
    // grants into the host-private source root, and the guest bundle
    // already lives in the extension's own container. Fresh bookmarks
    // are minted on every launch, so staleness never accumulates.
    NSString *boxRootPath = rootPath.length ? rootPath : BoxStorageRootPath();
    if (!boxRootPath) {
        [BoxGuestSceneViewController boxLog:@"box storage root unavailable"];
        return nil;
    }
    [NSFileManager.defaultManager createDirectoryAtPath:boxRootPath
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *appPath = [[boxRootPath stringByAppendingPathComponent:@"Library"]
        stringByAppendingPathComponent:appID];
    NSDictionary<NSString *, NSString *> *bookmarkPaths = @{
        @"guest": [appPath stringByAppendingPathComponent:@"Guest"],
        @"container": [[appPath stringByAppendingPathComponent:@"Containers"]
            stringByAppendingPathComponent:containerID],
        @"log": [boxRootPath stringByAppendingPathComponent:@"box.log"],
    };
    NSMutableDictionary<NSString *, NSData *> *bookmarks = [NSMutableDictionary dictionary];
    for (NSString *name in bookmarkPaths) {
        NSString *path = bookmarkPaths[name];
        if ([name isEqualToString:@"log"] &&
            ![NSFileManager.defaultManager fileExistsAtPath:path]) {
            [NSData.data writeToFile:path atomically:YES];
        }
        NSData *bookmark = [[NSURL fileURLWithPath:path]
            bookmarkDataWithOptions:(1 << 11) includingResourceValuesForKeys:nil
                      relativeToURL:nil error:&error];
        if (!bookmark) {
            [BoxGuestSceneViewController boxLog:[NSString stringWithFormat:
                @"bookmark %@ failed: %@", name, error]];
            // The log bookmark is diagnostic only; guest/container
            // access is the launch itself.
            if (![name isEqualToString:@"log"]) return nil;
            continue;
        }
        bookmarks[name] = bookmark;
    }

    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{
        @"box.selectedAppID": appID,
        @"box.selectedContainerID": containerID,
        @"box.hostHomePath": NSHomeDirectory(),
        @"box.rootPath": boxRootPath,
        @"box.hostBundleID": NSBundle.mainBundle.bundleIdentifier ?: @"",
        @"bookmarks": [bookmarks copy],
    };

    __weak typeof(self) weakSelf = self;
    [_extension setRequestCancellationBlock:^(NSUUID *uuid, NSError *error) {
        [BoxGuestSceneViewController boxLog:[NSString stringWithFormat:@"request cancelled: %@", error]];
        dispatch_async(dispatch_get_main_queue(), ^{
            BoxGuestSceneViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.extensionExited = YES;
            [strongSelf appTerminationCleanUp];
            [strongSelf.delegate boxGuestSceneVC:strongSelf didInitializeWithError:error];
        });
    }];
    [_extension setRequestInterruptionBlock:^(NSUUID *uuid) {
        [BoxGuestSceneViewController boxLog:@"request interrupted"];
        dispatch_async(dispatch_get_main_queue(), ^{
            BoxGuestSceneViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.extensionExited = YES;
            [strongSelf appTerminationCleanUp];
        });
    }];
    [_extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *identifier) {
        // The completion queue is not documented as the main queue;
        // all controller state is main-queue only.
        dispatch_async(dispatch_get_main_queue(), ^{
            BoxGuestSceneViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!identifier) {
                NSError *error = [NSError errorWithDomain:@"BoxLiveProcess" code:2
                    userInfo:@{NSLocalizedDescriptionKey: @"客进程启动失败，已回退经典模式。"}];
                strongSelf.extensionExited = YES;
                [strongSelf.delegate boxGuestSceneVC:strongSelf didInitializeWithError:error];
                return;
            }
            strongSelf.identifier = identifier;
            strongSelf.pid = [strongSelf.extension pidForRequestIdentifier:identifier];
            [BoxGuestSceneViewController boxLog:[NSString stringWithFormat:@"guest process started pid=%d", strongSelf.pid]];
            if (strongSelf.terminationRequested) {
                // Closed while starting: kill the just-spawned process,
                // never build a presenter for it.
                [strongSelf killExtensionProcess];
                strongSelf.extensionExited = YES;
                [strongSelf.delegate boxGuestSceneVC:strongSelf didInitializeWithError:nil];
                [strongSelf appTerminationCleanUp];
                return;
            }
            [strongSelf.delegate boxGuestSceneVC:strongSelf didInitializeWithError:nil];
            [strongSelf setUpAppPresenter];
        });
    }];
    return self;
}

- (BOOL)isSceneReady {
    return _sceneReady;
}

// Host-drawn home button overlaying the guest scene (LiveContainer
// dock-home shape): drawn and handled by the Seal process, so return
// works even when the guest is hung, its tweak hooks never loaded, or
// every guest-side return channel is dropped by the sandbox. The
// guest-internal home button remains as an auxiliary path.
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImage *house = [UIImage systemImageNamed:@"house.fill"];
    [button setImage:house forState:UIControlStateNormal];
    button.tintColor = UIColor.whiteColor;
    button.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.45];
    button.layer.cornerRadius = 24;
    button.layer.borderWidth = 0.5;
    button.layer.borderColor =
        [UIColor.whiteColor colorWithAlphaComponent:0.35].CGColor;
    button.accessibilityLabel = @"返回 Seal";
    button.accessibilityIdentifier = @"box-host-home-button";
    [button addTarget:self action:@selector(homeButtonTapped)
     forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:button];
    [NSLayoutConstraint activateConstraints:@[
        [button.widthAnchor constraintEqualToConstant:48],
        [button.heightAnchor constraintEqualToConstant:48],
        [button.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor
                                             constant:16],
        [button.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor
                                            constant:-16],
    ]];
    self.homeButton = button;
}

- (void)homeButtonTapped {
    [BoxGuestSceneViewController boxLog:[NSString stringWithFormat:
        @"host overlay home tapped container=%@", self.containerID]];
    if (self.onReturnHome) self.onReturnHome();
}

- (void)failSceneSetup:(NSString *)reason {
    [BoxGuestSceneViewController boxLog:[NSString stringWithFormat:@"scene setup failed: %@", reason]];
    // A guest without a scene is a black screen with no way back; kill
    // it and report exit so the manager falls back / cleans up.
    [self killExtensionProcess];
    self.extensionExited = YES;
    [self appTerminationCleanUp];
}

- (void)setUpAppPresenter {
    if (self.terminationRequested || self.extensionExited) return;
    if (self.pid <= 0) {
        [self failSceneSetup:@"no guest pid"];
        return;
    }
    Class predicateClass = BoxResolvePrivateClass(
        @"RBSProcessPredicate", @selector(predicateMatchingIdentifier:));
    RBSProcessPredicate *predicate = [predicateClass predicateMatchingIdentifier:@(self.pid)];
    Class processManagerClass = BoxResolvePrivateClass(
        @"FBProcessManager", @selector(sharedInstance));
    FBProcessManager *manager = [processManagerClass sharedInstance];
    RBSProcessHandle *processHandle = predicate
        ? [BoxResolvePrivateClass(@"RBSProcessHandle",
               @selector(handleForPredicate:error:))
               handleForPredicate:predicate error:nil] : nil;
    if (!processHandle || !manager) {
        [self failSceneSetup:@"no process handle"];
        return;
    }
    [manager registerProcessForAuditToken:processHandle.auditToken];
    UIApplicationSceneSpecification *specification = [UIApplicationSceneSpecification specification];
    if (!specification) {
        [self failSceneSetup:@"no scene specification"];
        return;
    }

    __weak typeof(self) weakSelf = self;
    void (^updateSceneSettings)(id) = ^void(UIMutableApplicationSceneSettings *settings) {
        BoxGuestSceneViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        settings.canShowAlerts = YES;
        settings.cornerRadiusConfiguration = [[PrivClass(BSCornerRadiusConfiguration) alloc] initWithTopLeft:strongSelf.view.layer.cornerRadius bottomLeft:strongSelf.view.layer.cornerRadius bottomRight:strongSelf.view.layer.cornerRadius topRight:strongSelf.view.layer.cornerRadius];
        settings.displayConfiguration = UIScreen.mainScreen.displayConfiguration;
        settings.foreground = YES;
        settings.level = 1;
        settings.persistenceIdentifier = strongSelf.containerID;
        settings.statusBarDisabled = NO;
        if (!strongSelf.usesHostingControllerAPI) {
            settings.safeAreaInsetsPortrait = strongSelf.view.safeAreaInsets;
        }
    };
    UIInterfaceOrientation initialOrientation = self.view.window.windowScene.interfaceOrientation;
    if (initialOrientation == UIInterfaceOrientationUnknown) {
        initialOrientation = UIInterfaceOrientationPortrait;
    }
    void (^updateSceneClientSettings)(id) = ^void(UIMutableApplicationSceneClientSettings *clientSettings) {
        clientSettings.interfaceOrientation = initialOrientation;
        clientSettings.statusBarStyle = 0;
    };

    if (@available(iOS 18.0, *)) {
        _UISceneHostingControllerAdvancedConfiguration *config = [[_UISceneHostingControllerAdvancedConfiguration alloc] initWithProcessIdentity:processHandle.identity];
        if (!config) {
            [self failSceneSetup:@"no hosting configuration"];
            return;
        }
        config.sceneSpecification = specification;
        if (@available(iOS 27.0, *)) {} else {
            config.additionalExtensions = [NSOrderedSet orderedSetWithArray:@[
                PrivClass(_UISceneHostingEventDeferringExtension),
            ]];
        }
        self.hostingController = [[_UISceneHostingController alloc] initWithAdvancedConfiguration:config];
        if (!self.hostingController) {
            [self failSceneSetup:@"no hosting controller"];
            return;
        }
        /// !! do NOT use self.hostingController.sceneView here as it breaks keyboard focus on iOS 26 below.
        self.contentView = self.hostingController.sceneViewController.view;
        if (!self.contentView) {
            [self failSceneSetup:@"no hosting content view"];
            return;
        }
        self.contentView.clipsToBounds = NO;
        self.presenter = [self.contentView valueForKey:@"_scenePresenter"];
        self.sceneID = self.presenter.identifier;
        FBScene *scene = self.presenter.scene;
        if (!self.presenter || !scene) {
            [self failSceneSetup:@"no presenter/scene"];
            return;
        }
        [scene configureParameters:^(FBSMutableSceneParameters *parameters) {
            [parameters updateSettingsWithBlock:updateSceneSettings];
            [parameters updateClientSettingsWithBlock:updateSceneClientSettings];
        }];

        _UISceneEventDeferringHostComponent *deferringComponent = self.hostingController._eventDeferringComponent;
        if (!deferringComponent) {
            // Keyboard focus may suffer; crashing the host would be worse.
            [BoxGuestSceneViewController boxLog:@"nil _UISceneEventDeferringHostComponent, continuing"];
        } else if (@available(iOS 27.0, *)) {
            [deferringComponent setValue:self forKey:@"_firstResponderTrackingSelectionPath"];
            deferringComponent.grantBehavior = 2;
            deferringComponent.selectionRequestBehavior = 2;
        }

        [self addChildViewController:self.hostingController.sceneViewController];

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center removeObserver:self.extension name:UIApplicationDidBecomeActiveNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationWillResignActiveNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationDidEnterBackgroundNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationWillEnterForegroundNotification object:UIApp];
    } else {
        self.sceneID = [NSString stringWithFormat:@"sceneID:%@-%@", @"LiveProcess", self.containerID];
        FBSMutableSceneDefinition *definition = [PrivClass(FBSMutableSceneDefinition) definition];
        definition.identity = [PrivClass(FBSSceneIdentity) identityForIdentifier:self.sceneID];
        definition.clientIdentity = [PrivClass(FBSSceneClientIdentity) identityForProcessIdentity:processHandle.identity];
        definition.specification = specification;
        if (!definition.identity || !definition.clientIdentity) {
            [self failSceneSetup:@"no legacy scene definition identity"];
            return;
        }

        FBSMutableSceneParameters *parameters = [PrivClass(FBSMutableSceneParameters) parametersForSpecification:specification];
        if (!parameters) {
            [self failSceneSetup:@"no legacy scene parameters"];
            return;
        }
        [parameters updateSettingsWithBlock:updateSceneSettings];
        [parameters updateClientSettingsWithBlock:updateSceneClientSettings];
        FBScene *scene = [[PrivClass(FBSceneManager) sharedInstance] createSceneWithDefinition:definition initialParameters:parameters];
        if (!scene) {
            [self failSceneSetup:@"legacy scene creation failed"];
            return;
        }
        self.presenter = [scene.uiPresentationManager createPresenterWithIdentifier:self.sceneID];
        if (!self.presenter) {
            [self failSceneSetup:@"legacy presenter creation failed"];
            return;
        }
        [self.presenter modifyPresentationContext:^(UIMutableScenePresentationContext *context) {
            context.appearanceStyle = 2;
        }];
        [self.presenter activate];

        self.contentView = [[UIView alloc] initWithFrame:self.view.bounds];
        self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        UIView *presentationView = self.presenter.presentationView;
        if (!presentationView) {
            [self failSceneSetup:@"legacy presentation view missing"];
            return;
        }
        presentationView.frame = self.contentView.bounds;
        presentationView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.contentView addSubview:presentationView];
    }
    if (!self.contentView) {
        [self failSceneSetup:@"no content view"];
        return;
    }
    self.contentView.frame = self.view.bounds;
    [self.view addSubview:self.contentView];
    if (self.homeButton) [self.view bringSubviewToFront:self.homeButton];
    self.contentView.layer.anchorPoint = CGPointMake(0, 0);
    self.contentView.layer.position = CGPointMake(0, 0);
    self.sceneReady = YES;
    [self registerSettingsDiffActionIfNeeded];
}

- (void)killExtensionProcess {
    if (!self.extension) return;
    if (self.identifier) {
        [self.extension cancelExtensionRequestWithIdentifier:self.identifier];
    }
    if (self.pid > 0 && getpgid(self.pid) > 0) {
        [self.extension _kill:SIGTERM];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            BoxGuestSceneViewController *strongSelf = weakSelf;
            if (strongSelf && strongSelf.pid > 0 && getpgid(strongSelf.pid) > 0) {
                [strongSelf.extension _kill:SIGKILL];
            }
        });
    }
}

- (void)terminate {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self terminate]; });
        return;
    }
    if (self.terminationRequested) return;
    self.terminationRequested = YES;
    // If the pid has not materialized yet, the begin-request completion
    // sees terminationRequested and kills the process there.
    [self killExtensionProcess];
}

#pragma mark - Settings diff action (host scene geometry changes)

- (void)registerSettingsDiffActionIfNeeded {
    UIWindowScene *scene = self.view.window.windowScene;
    if (!scene || !self.sceneID || self.registeredDiffScene == scene) return;
    [self unregisterSettingsDiffAction];
    [scene _registerSettingsDiffActionArray:@[self] forKey:self.sceneID];
    self.registeredDiffScene = scene;
}

- (void)unregisterSettingsDiffAction {
    if (self.registeredDiffScene && self.sceneID) {
        [self.registeredDiffScene _unregisterSettingsDiffActionArrayForKey:self.sceneID];
    }
    self.registeredDiffScene = nil;
}

- (void)_performActionsForUIScene:(UIScene *)scene
             withUpdatedFBSScene:(id)fbsScene
                    settingsDiff:(FBSSceneSettingsDiff *)diff
                    fromSettings:(id)settings
               transitionContext:(id)context
             lifecycleActionType:(uint32_t)actionType {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateFrameWithSettingsBlock:nil];
    });
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self registerSettingsDiffActionIfNeeded];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (!self.presentingViewController) {
        [self unregisterSettingsDiffAction];
    }
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (self.homeButton) [self.view bringSubviewToFront:self.homeButton];
    if (!self.usesHostingControllerAPI && self.contentView) {
        // Legacy path: keep the container and presentation views glued
        // to the host bounds; nothing else sizes them.
        self.contentView.frame = self.view.bounds;
        self.presenter.presentationView.frame = self.contentView.bounds;
    }
    [self updateFrameWithSettingsBlock:nil];
}

- (void)updateFrameWithSettingsBlock:(void (^)(UIMutableApplicationSceneSettings *settings))block {
    if (!self.presenter) return;
    __block int currentDebounceToken = ++_resizeDebounceToken;
    dispatch_block_t queueBlock = ^{
        if (currentDebounceToken != self.resizeDebounceToken) {
            return;
        }
        [self updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            settings.deviceOrientation = UIDevice.currentDevice.orientation;
            settings.interfaceOrientation = self.view.window.windowScene.interfaceOrientation;
            CGRect frame = self.view.frame;
            if (UIInterfaceOrientationIsLandscape(settings.interfaceOrientation)) {
                CGSize size = frame.size;
                frame.size.width = size.height;
                frame.size.height = size.width;
            }
            settings.frame = frame;
            if (!self.usesHostingControllerAPI) {
                settings.safeAreaInsetsPortrait = self.view.safeAreaInsets;
            }
            if (block) {
                block(settings);
            }
        }];
    };
    dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC));
    dispatch_after(delay, dispatch_get_main_queue(), queueBlock);
}

- (void)updateSettingsWithBlock:(void (^)(UIMutableApplicationSceneSettings *settings))updateSettingsBlock {
    if (!self.presenter || !self.presenter.scene) return;
    if (!self.hostingController && self.contentView) {
        [self.presenter.scene updateSettingsWithBlock:updateSettingsBlock];
        return;
    }
    UIMutableApplicationSceneSettings *tempSettings = [self.presenter.scene.settings mutableCopy];
    if (!tempSettings) {
        tempSettings = [UIMutableApplicationSceneSettings new];
    }
    updateSettingsBlock(tempSettings);
    CGRect frame = tempSettings.frame;
    if (UIInterfaceOrientationIsLandscape(tempSettings.interfaceOrientation)) {
        frame = CGRectMake(frame.origin.x, frame.origin.y, frame.size.height, frame.size.width);
    }
    if (self.contentView) {
        frame.origin = CGPointZero;
        self.contentView.frame = frame;
    } else {
        self.view.frame = frame;
    }
}

- (BOOL)isProcessAlive {
    return _pid > 0 && getpgid(_pid) > 0;
}

- (BOOL)isAppRunning {
    if (_extensionExited || _pid <= 0) return NO;
    if (getpgid(_pid) <= 0) return NO;
    // Bind the pid to this extension request so a recycled pid cannot
    // make a dead guest look alive.
    if (_identifier && _extension) {
        return [_extension pidForRequestIdentifier:_identifier] == _pid;
    }
    return YES;
}

- (void)invalidateSceneResources {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self invalidateSceneResources]; });
        return;
    }
    if (_sceneResourcesInvalidated) return;
    _sceneResourcesInvalidated = YES;
    _sceneReady = NO;
    [self unregisterSettingsDiffAction];
    if (self.sceneID) {
        [[PrivClass(FBSceneManager) sharedInstance] destroyScene:self.sceneID withTransitionContext:nil];
    }
    if (self.hostingController) {
        if (@available(iOS 17.0, *)) {
            // Break the possible deferring-component retain cycle
            // (hosting controller -> component -> this controller).
            _UISceneEventDeferringHostComponent *deferringComponent =
                self.hostingController._eventDeferringComponent;
            if (deferringComponent) {
                @try {
                    [deferringComponent setValue:nil forKey:@"_firstResponderTrackingSelectionPath"];
                } @catch (__unused NSException *exception) {
                }
            }
            [self.hostingController invalidate];
            [self.hostingController.sceneViewController removeFromParentViewController];
            self.hostingController = nil;
        }
    } else if (self.presenter) {
        [self.presenter deactivate];
        [self.presenter invalidate];
    }
    self.presenter = nil;
    [self.contentView removeFromSuperview];
    self.contentView = nil;
}

- (void)appTerminationCleanUp {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self appTerminationCleanUp]; });
        return;
    }
    if (_isAppTerminationCleanUpCalled) return;
    _isAppTerminationCleanUpCalled = YES;
    [self invalidateSceneResources];
    [self.delegate boxGuestSceneVCAppDidExit:self];
}

- (void)dealloc {
    [BoxGuestSceneViewController boxLog:[NSString stringWithFormat:@"guest scene vc dealloc container=%@", _containerID]];
    // Capture the resources, not self: dealloc must not resurrect the
    // controller through a retained block.
    NSString *sceneID = _sceneID;
    _UIScenePresenter *presenter = _presenter;
    _UISceneHostingController *hostingController = nil;
    if (@available(iOS 17.0, *)) {
        hostingController = _hostingController;
    }
    UIWindowScene *diffScene = _registeredDiffScene;
    BOOL alreadyInvalidated = _sceneResourcesInvalidated;
    if (alreadyInvalidated) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (diffScene && sceneID) {
            [diffScene _unregisterSettingsDiffActionArrayForKey:sceneID];
        }
        if (sceneID) {
            [[PrivClass(FBSceneManager) sharedInstance] destroyScene:sceneID withTransitionContext:nil];
        }
        if (hostingController) {
            if (@available(iOS 17.0, *)) {
                _UISceneEventDeferringHostComponent *deferringComponent =
                    hostingController._eventDeferringComponent;
                if (deferringComponent) {
                    @try {
                        [deferringComponent setValue:nil forKey:@"_firstResponderTrackingSelectionPath"];
                    } @catch (__unused NSException *exception) {
                    }
                }
                [hostingController invalidate];
                [hostingController.sceneViewController removeFromParentViewController];
            }
        } else if (presenter) {
            [presenter deactivate];
            [presenter invalidate];
        }
    });
}

- (void)openURLScheme:(NSString *)urlString {
    NSURL *url = urlString ? [NSURL URLWithString:urlString] : nil;
    if (!url || !self.presenter.scene) return;
    [self.presenter.scene updateSettingsWithTransitionBlock:^(id settings) {
        UIApplicationSceneTransitionContext *context = [UIApplicationSceneTransitionContext new];
        context.payload = @{UIApplicationLaunchOptionsURLKey: urlString};
        context.actions = [NSSet setWithObject:[[UIOpenURLAction alloc] initWithURL:url]];
        return context;
    }];
}

- (BOOL)usesHostingControllerAPI {
    return _hostingController != nil;
}

@end
