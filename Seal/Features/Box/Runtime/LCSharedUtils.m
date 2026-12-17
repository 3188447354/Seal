// Seal Box runtime: ported from LiveContainer upstream
// (upstream/LiveContainer, AGPL-3.0; see upstream/LiveContainer/LICENSE),
// adapted to Seal's BoxV2 layout and classic-mode-only phase 1.
// Removed vs upstream: SideStore/AltStore AppGroup probing, certificate
// password (JIT-less state is the prepared guest bundle), TrollStore JIT
// relaunch, container lock, shared-app folders, default-container lookup.
#import "LCSharedUtils.h"
#import "FoundationPrivate.h"
#import "UIKitPrivate.h"
#import "BoxUtils.h"
#import "BoxRuntimeBootstrap.h"
#import <Security/Security.h>
#include <signal.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/file.h>
#include <unistd.h>
@import MachO;

extern NSUserDefaults *boxHostDefaults;

NSString *BoxLegacyStorageRootPath(void) {
    const char *hostHome = getenv("BOX_HOST_HOME");
    NSString *home = hostHome ? @(hostHome) : NSHomeDirectory();
    if (!home.length) return nil;
    return [home stringByAppendingPathComponent:
        @"Library/Application Support/Seal/BoxV2"];
}

// Defined below (box.log writer shared shape); the storage resolution
// logs its outcome once through it.
static void BoxAppendLogLine(NSString *path, NSString *entry);

// The registered App Group name is not always the declared base name:
// free-account signing maps group.com.mjorb.seal.widgets to
// group.com.mjorb.seal.widgets.<TeamID> and the signed entitlements of
// host and BoxLiveProcess carry only the suffixed name (2026-12-17
// device log). Probing only the base name returned nil, storage fell
// back to the host-private root, and every multitask guest died on the
// sandbox mmap block before the classic-relaunch fallback. Probe the
// actual names in the same order as the Swift mirror (BoxStorage):
// own-entitlement groups, signing-rewritten ALTAppGroups, base+team
// suffix from the own bundle ID, then the base name.
// containerURL... returns nil for a group this process is not entitled
// to (device-proven by the base-name miss), so probing is safe.
static BOOL BoxIsWidgetGroup(NSString *value) {
    static NSString *base = @"group.com.mjorb.seal.widgets";
    if ([value isEqualToString:base]) return YES;
    // Registered forms are base or base.<single label> (free-account
    // signing appends the 10-char team ID). A multi-label or wildcard
    // suffix is not a container this install can own; probing it could
    // resolve a foreign container, so reject it as a candidate.
    if (![value hasPrefix:[base stringByAppendingString:@"."]]) return NO;
    NSString *suffix = [value substringFromIndex:base.length + 1];
    return suffix.length > 0 && ![suffix containsString:@"."] &&
        ![suffix containsString:@"*"];
}

NSArray<NSString *> *BoxEntitledAppGroups(void) {
#if TARGET_OS_SIMULATOR
    return @[];
#else
    void *taskSelf = SecTaskCreateFromSelf(NULL);
    if (!taskSelf) return @[];
    CFErrorRef error = NULL;
    CFTypeRef groups = SecTaskCopyValueForEntitlement(
        taskSelf, CFSTR("com.apple.security.application-groups"), &error);
    if (error) CFRelease(error);
    NSArray<NSString *> *result = @[];
    if (groups && CFGetTypeID(groups) == CFArrayGetTypeID()) {
        NSMutableArray<NSString *> *strings = [NSMutableArray array];
        for (id value in (__bridge NSArray *)groups) {
            if ([value isKindOfClass:NSString.class]) [strings addObject:value];
        }
        result = [strings copy];
    }
    if (groups) CFRelease(groups);
    CFRelease(taskSelf);
    return result;
#endif
}

static NSArray<NSString *> *BoxStorageGroupCandidates(void) {
    static NSString *base = @"group.com.mjorb.seal.widgets";
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    void (^append)(id) = ^(id value) {
        if ([value isKindOfClass:NSString.class] &&
            BoxIsWidgetGroup(value) &&
            ![candidates containsObject:value]) {
            [candidates addObject:value];
        }
    };
    // Suffixed (actually registered) names before the bare base name.
    void (^appendSuffixedFirst)(NSArray *) = ^(NSArray *values) {
        for (id value in values) {
            if (![value isEqual:base]) append(value);
        }
    };
    // 1. This process's own signed entitlements (exact registered names;
    //    correct in host, extension and classic guest alike).
    appendSuffixedFirst(BoxEntitledAppGroups());
    // 2. ALTAppGroups rewritten at signing time in the own bundle.
    id declared = [NSBundle.mainBundle objectForInfoDictionaryKey:@"ALTAppGroups"];
    if ([declared isKindOfClass:NSArray.class]) {
        appendSuffixedFirst(declared);
    }
    // 3. Team suffix carried by the own bundle ID
    //    (com.mjorb.seal.<TeamID>[.BoxLiveProcess]).
    NSArray<NSString *> *parts =
        [NSBundle.mainBundle.bundleIdentifier componentsSeparatedByString:@"."];
    if (parts.count >= 4 &&
        [parts[0] isEqualToString:@"com"] &&
        [parts[1] isEqualToString:@"mjorb"] &&
        [parts[2] isEqualToString:@"seal"] &&
        parts[3].length == 10 &&
        [parts[3] rangeOfCharacterFromSet:
            NSCharacterSet.alphanumericCharacterSet.invertedSet].location == NSNotFound) {
        append([NSString stringWithFormat:@"%@.%@", base, parts[3]]);
    }
    // 4. Declared base name.
    append(base);
    return candidates;
}

NSString *BoxStorageRootPath(void) {
    const char *preset = getenv("BOX_ROOT_PATH");
    if (preset && preset[0]) return @(preset);
    static NSString *cachedRoot = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSArray<NSString *> *candidates = BoxStorageGroupCandidates();
        NSString *winner = nil;
        NSString *root = nil;
        for (NSString *candidate in candidates) {
            NSURL *group = [NSFileManager.defaultManager
                containerURLForSecurityApplicationGroupIdentifier:candidate];
            if (group) {
                winner = candidate;
                root = [group.path stringByAppendingPathComponent:@"Seal/BoxV2"];
                break;
            }
        }
        if (!root) {
            root = BoxLegacyStorageRootPath();
        }
        cachedRoot = [root copy];
        // One resolution line per process (suffix shape only, never the
        // team value), so a legacy fallback — multitask guests then
        // cannot mmap — is visible with its reason in box.log.
        if (cachedRoot) {
            [NSFileManager.defaultManager createDirectoryAtPath:cachedRoot
                withIntermediateDirectories:YES attributes:nil error:nil];
            NSMutableArray<NSString *> *shapes = [NSMutableArray array];
            for (NSString *candidate in candidates) {
                [shapes addObject:[candidate isEqualToString:
                    @"group.com.mjorb.seal.widgets"]
                    ? @"base" : @"base+team-suffix"];
            }
            NSString *line = winner
                ? [NSString stringWithFormat:
                    @"%@ pid=%d box storage resolved app-group=%@ candidates=[%@]\n",
                    NSDate.date, getpid(),
                    [winner isEqualToString:@"group.com.mjorb.seal.widgets"]
                        ? @"base" : @"base+team-suffix",
                    [shapes componentsJoinedByString:@","]]
                : [NSString stringWithFormat:
                    @"%@ pid=%d box storage fallback legacy-private-root "
                    @"candidates=[%@] all container lookups nil; "
                    @"multitask guest mmap will be sandbox-blocked\n",
                    NSDate.date, getpid(),
                    [shapes componentsJoinedByString:@","]];
            BoxAppendLogLine(
                [cachedRoot stringByAppendingPathComponent:@"box.log"], line);
        }
    });
    return cachedRoot;
}

// MARK: - Escape staging (no usable App Group)
//
// When no group container is usable by both host and extension (profile
// without the group, host/extension group mismatch after a resign), the
// multitask guest still has to mmap its executable from somewhere the
// extension sandbox allows: its own data container. The host stages the
// guest bundle there through the hotd0g sandbox-extension channel
// (Glass/WCHotd0gGrant, dlsym-resolved: Glass is linked into the host
// binary only, and -export_dynamic makes the symbol findable; the
// extension binary neither links Glass nor calls this). Guest data and
// box.log stay in the source root behind symlinks, granted to the
// extension by the per-launch container/log bookmarks, so staging never
// forks guest data. The carrier behind hotd0g is bootstrapped from the
// iCloud Drive provider bookmark automatically (WCHLoadCarrier) — no
// user-picked folder — but it does need iCloud Drive present; when the
// carrier is missing the classified failure ("carrier: ...") is
// returned for the UI/log instead of a silent classic fallback.
static NSString *BoxEscapeCachedRoot;
static int64_t BoxEscapeGrantHandle = -1;

typedef int64_t (*BoxHotd0gGrantFn)(NSString *, NSString *_Nullable *_Nullable);
typedef void (*BoxHotd0gReleaseFn)(int64_t);

static NSString *BoxExtensionContainerPath(NSString *extensionID,
                                           NSString **failure) {
    // Fast path: LaunchServices knows the extension's data container.
    // The path alone is not access — the hotd0g grant below is what
    // lets the host write into it — but it avoids enumerating every
    // PluginKitPlugin container when it answers.
    NSString *proxyPath = nil;
    Class proxyClass = NSClassFromString(@"LSPlugInKitProxy");
    SEL proxySelector = NSSelectorFromString(@"plugInKitProxyForIdentifier:");
    if (proxyClass && [proxyClass respondsToSelector:proxySelector]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id proxy = [proxyClass performSelector:proxySelector
                                    withObject:extensionID];
#pragma clang diagnostic pop
        for (NSString *key in @[@"dataContainerURL", @"containerURL"]) {
            if (proxy && [proxy respondsToSelector:NSSelectorFromString(key)]) {
                id value = [proxy valueForKey:key];
                if ([value isKindOfClass:NSURL.class] &&
                    [[value path] containsString:@"PluginKitPlugin"]) {
                    proxyPath = [value path];
                    break;
                }
            }
        }
    }

    BoxHotd0gGrantFn grant = (BoxHotd0gGrantFn)dlsym(RTLD_DEFAULT, "WCHotd0gGrant");
    BoxHotd0gReleaseFn release =
        (BoxHotd0gReleaseFn)dlsym(RTLD_DEFAULT, "WCHotd0gRelease");
    if (!grant) {
        if (failure) *failure = @"hotd0g-unavailable: grant symbol not in this process";
        return nil;
    }
    NSString *method = nil;
    int64_t handle = grant(@"/private/var/mobile/Containers", &method);
    if (handle < 0) {
        if (failure) *failure = method ?: @"hotd0g-unavailable: grant failed";
        return nil;
    }
    NSString *found = proxyPath;
    if (!found) {
        NSString *pluginRoot =
            @"/private/var/mobile/Containers/Data/PluginKitPlugin";
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *entry in [fm contentsOfDirectoryAtPath:pluginRoot
                                                         error:nil] ?: @[]) {
            NSString *container = [pluginRoot stringByAppendingPathComponent:entry];
            NSString *plist = [container stringByAppendingPathComponent:
                @".com.apple.mobile_container_manager.metadata.plist"];
            id ident = [NSDictionary dictionaryWithContentsOfFile:plist]
                [@"MCMMetadataIdentifier"];
            if ([ident isKindOfClass:NSString.class] &&
                [ident isEqualToString:extensionID]) {
                found = container;
                break;
            }
        }
    }
    if (!found) {
        if (release) release(handle);
        if (failure) {
            *failure = @"extension container not found "
                @"(BoxLiveProcess has not run yet)";
        }
        return nil;
    }
    // Held for the host process lifetime: releasing it would revoke
    // flag/log access under running escape guests (WCSandbox precedent).
    BoxEscapeGrantHandle = handle;
    return found;
}

NSString *BoxEscapeStagingRootPath(NSString **failure) {
    if (failure) *failure = nil;
    @synchronized (BoxSharedUtils.class) {
        if (BoxEscapeCachedRoot) return BoxEscapeCachedRoot;
        if (getenv("BOX_LIVEPROCESS")) {
            // Inside the extension the staging root is simply its own
            // home; the host passes the resolved path via BOX_ROOT_PATH.
            NSString *root = [NSHomeDirectory() stringByAppendingPathComponent:
                @"Library/Application Support/Seal/BoxV2"];
            BoxEscapeCachedRoot = [root copy];
            return BoxEscapeCachedRoot;
        }
        NSString *hostID = NSBundle.mainBundle.bundleIdentifier;
        if (!hostID.length) {
            if (failure) *failure = @"host bundle identifier unavailable";
            return nil;
        }
        NSString *extensionID = [hostID stringByAppendingString:@".BoxLiveProcess"];
        NSString *container = BoxExtensionContainerPath(extensionID, failure);
        if (!container) return nil;
        NSString *root = [container stringByAppendingPathComponent:
            @"Library/Application Support/Seal/BoxV2"];
        NSError *error = nil;
        if (![NSFileManager.defaultManager createDirectoryAtPath:root
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:&error]) {
            if (failure) {
                *failure = [NSString stringWithFormat:
                    @"escape staging root not writable: %@ (errno=%d)",
                    error.localizedDescription ?: @"unknown", errno];
            }
            return nil;
        }
        BoxEscapeCachedRoot = [root copy];
        return BoxEscapeCachedRoot;
    }
}

static BOOL BoxEnsureSymlink(NSString *path, NSString *target,
                             NSString *logPath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *existing = [fm destinationOfSymbolicLinkAtPath:path error:nil];
    if ([existing isEqualToString:target]) return YES;
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:path isDirectory:&isDir]) {
        if (isDir && !existing) {
            // A real directory here is forked guest data from an older
            // staging shape: preserve it aside, never delete it.
            NSString *backup = [NSString stringWithFormat:@"%@.escape-backup-%lld",
                path, (long long)NSDate.date.timeIntervalSince1970];
            if (![fm moveItemAtPath:path toPath:backup error:nil]) return NO;
            BoxAppendLogLine(logPath, [NSString stringWithFormat:
                @"%@ pid=%d escape staging preserved forked dir at %@\n",
                NSDate.date, getpid(), backup.lastPathComponent]);
        } else if (![fm removeItemAtPath:path error:nil]) {
            return NO;
        }
    }
    return [fm createSymbolicLinkAtPath:path
                    withDestinationPath:target error:nil];
}

NSString *BoxPrepareEscapeStaging(NSString *appID, NSString *containerID,
                                  NSString *sourceRoot, NSString **failure) {
    if (failure) *failure = nil;
    NSString *root = BoxEscapeStagingRootPath(failure);
    if (!root) return nil;
    if (!appID.length || [appID containsString:@"/"] ||
        !containerID.length || [containerID containsString:@"/"] ||
        !sourceRoot.length) {
        if (failure) *failure = @"escape staging: invalid app/container/source";
        return nil;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *logPath = [sourceRoot stringByAppendingPathComponent:@"box.log"];
    void (^log)(NSString *) = ^(NSString *line) {
        BoxAppendLogLine(logPath, [NSString stringWithFormat:
            @"%@ pid=%d %@\n", NSDate.date, getpid(), line]);
    };
    NSString *sourceApp = [[sourceRoot stringByAppendingPathComponent:@"Library"]
        stringByAppendingPathComponent:appID];
    NSString *sourceGuest = [sourceApp stringByAppendingPathComponent:@"Guest"];
    NSMutableArray<NSString *> *guestApps = [NSMutableArray array];
    for (NSString *entry in [fm contentsOfDirectoryAtPath:sourceGuest
                                                     error:nil] ?: @[]) {
        if ([entry.pathExtension isEqualToString:@"app"]) [guestApps addObject:entry];
    }
    if (guestApps.count != 1) {
        if (failure) {
            *failure = [NSString stringWithFormat:
                @"escape staging: guest bundle not found or ambiguous (%lu .app)",
                (unsigned long)guestApps.count];
        }
        return nil;
    }
    NSString *bundleName = guestApps.firstObject;
    NSString *sourceBundle = [sourceGuest stringByAppendingPathComponent:bundleName];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
        [sourceBundle stringByAppendingPathComponent:@"Info.plist"]];
    NSString *executable = info[@"CFBundleExecutable"];
    if (![executable isKindOfClass:NSString.class] || !executable.length) {
        if (failure) *failure = @"escape staging: guest executable name missing";
        return nil;
    }
    // Stamp: bundle identity + executable/Info.plist size+mtime. A
    // re-prepare/re-sign rewrites the executable, so the stamp moves.
    NSMutableString *stamp = [NSMutableString stringWithString:bundleName];
    for (NSString *name in @[executable, @"Info.plist"]) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:
            [sourceBundle stringByAppendingPathComponent:name] error:nil];
        [stamp appendFormat:@"|%@:%llu:%.0f", name,
            [attrs[NSFileSize] unsignedLongLongValue],
            [attrs[NSFileModificationDate] timeIntervalSince1970]];
    }

    NSString *stagingApp = [[root stringByAppendingPathComponent:@"Library"]
        stringByAppendingPathComponent:appID];
    NSError *error = nil;
    for (NSString *dir in @[stagingApp,
                            [stagingApp stringByAppendingPathComponent:@"Tweaks"]]) {
        if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                            attributes:nil error:&error]) {
            if (failure) {
                *failure = [NSString stringWithFormat:
                    @"escape staging: cannot create staging dirs: %@",
                    error.localizedDescription ?: @"unknown"];
            }
            return nil;
        }
    }
    NSString *stampPath = [stagingApp stringByAppendingPathComponent:@".escape-stamp"];
    NSString *stagingGuest = [stagingApp stringByAppendingPathComponent:@"Guest"];
    NSString *stagedBundle = [stagingGuest stringByAppendingPathComponent:bundleName];
    BOOL stampMatches = [[NSString stringWithContentsOfFile:stampPath
                                                   encoding:NSUTF8StringEncoding
                                                      error:nil]
        isEqualToString:stamp] && [fm fileExistsAtPath:stagedBundle];
    if (!stampMatches) {
        log([NSString stringWithFormat:
            @"escape staging copying guest bundle app=%@", appID]);
        NSString *tmpGuest = [NSString stringWithFormat:@"%@.tmp-%d",
            stagingGuest, getpid()];
        [fm removeItemAtPath:tmpGuest error:nil];
        if (![fm copyItemAtPath:sourceGuest toPath:tmpGuest error:&error]) {
            [fm removeItemAtPath:tmpGuest error:nil];
            if (failure) {
                *failure = [NSString stringWithFormat:
                    @"escape staging: guest copy failed: %@",
                    error.localizedDescription ?: @"unknown"];
            }
            log([NSString stringWithFormat:@"escape staging copy failed: %@",
                 *failure]);
            return nil;
        }
        NSString *oldGuest = [stagingGuest stringByAppendingString:@".old"];
        [fm removeItemAtPath:oldGuest error:nil];
        if ([fm fileExistsAtPath:stagingGuest] &&
            ![fm moveItemAtPath:stagingGuest toPath:oldGuest error:&error]) {
            [fm removeItemAtPath:tmpGuest error:nil];
            if (failure) {
                *failure = [NSString stringWithFormat:
                    @"escape staging: cannot swap staged guest: %@",
                    error.localizedDescription ?: @"unknown"];
            }
            return nil;
        }
        if (![fm moveItemAtPath:tmpGuest toPath:stagingGuest error:&error]) {
            // Roll the previous staged copy back; a half-swapped Guest
            // must never be what the extension tries to mmap.
            if ([fm fileExistsAtPath:oldGuest]) {
                [fm moveItemAtPath:oldGuest toPath:stagingGuest error:nil];
            }
            if (failure) {
                *failure = [NSString stringWithFormat:
                    @"escape staging: cannot install staged guest: %@",
                    error.localizedDescription ?: @"unknown"];
            }
            return nil;
        }
        [fm removeItemAtPath:oldGuest error:nil];
        [stamp writeToFile:stampPath atomically:YES
                  encoding:NSUTF8StringEncoding error:nil];
        log([NSString stringWithFormat:
            @"escape staging guest bundle ready app=%@", appID]);
    }
    // Data + log stay single-copy in the source root.
    if (![fm fileExistsAtPath:logPath]) {
        [fm createDirectoryAtPath:sourceRoot withIntermediateDirectories:YES
                       attributes:nil error:nil];
        [NSData.data writeToFile:logPath atomically:YES];
    }
    if (!BoxEnsureSymlink([stagingApp stringByAppendingPathComponent:@"Containers"],
                          [sourceApp stringByAppendingPathComponent:@"Containers"],
                          logPath) ||
        !BoxEnsureSymlink([root stringByAppendingPathComponent:@"box.log"],
                          logPath, logPath)) {
        if (failure) *failure = @"escape staging: cannot link container/log";
        return nil;
    }
    // Prune staged bundles of guests deleted from the source library,
    // so the extension container does not accumulate dead copies.
    NSString *stagingLibrary = [root stringByAppendingPathComponent:@"Library"];
    NSSet<NSString *> *sourceApps = [NSSet setWithArray:
        [fm contentsOfDirectoryAtPath:
            [sourceRoot stringByAppendingPathComponent:@"Library"] error:nil] ?: @[]];
    for (NSString *entry in [fm contentsOfDirectoryAtPath:stagingLibrary
                                                     error:nil] ?: @[]) {
        if (![entry isEqualToString:appID] && ![sourceApps containsObject:entry]) {
            [fm removeItemAtPath:[stagingLibrary stringByAppendingPathComponent:entry]
                           error:nil];
            log([NSString stringWithFormat:
                @"escape staging pruned deleted guest %@", entry]);
        }
    }
    log([NSString stringWithFormat:
        @"escape staging ready app=%@ container=%@", appID, containerID]);
    return root;
}
extern NSBundle *boxHostBundle;
extern NSString *boxHostBundleIdValue;

NSString *FBSOpenApplicationOptionKeyActivateAsClassic = @"__ActivateAsClassic";
NSString *FBSOpenApplicationOptionKeyPayloadURL = @"__PayloadURL";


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

Class BoxResolvePrivateClass(NSString *name, SEL markerSelector) {
    if (!name.length) return Nil;
    static NSMutableDictionary<NSString *, Class> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%s", name,
        markerSelector ? sel_getName(markerSelector) : ""];
    @synchronized (cache) {
        if (cache[cacheKey]) return cache[cacheKey];
    }
    BOOL (^verifies)(Class) = ^BOOL(Class cls) {
        if (!cls) return NO;
        if (!markerSelector) return YES;
        return [cls respondsToSelector:markerSelector] ||
            [cls instancesRespondToSelector:markerSelector];
    };
    Class found = Nil;
    // Level 1: exact name.
    Class exact = objc_lookUpClass(name.UTF8String);
    if (verifies(exact)) found = exact;
    // Level 2: module-prefixed variants (private frameworks rename
    // classes with FB/RBS/BS/LS-style prefixes across OS versions).
    if (!found) {
        for (NSString *prefix in @[@"_", @"FB", @"RBS", @"BS", @"LS",
                                   @"_LS", @"UI", @"_UI"]) {
            Class candidate = objc_lookUpClass(
                [prefix stringByAppendingString:name].UTF8String);
            if (verifies(candidate)) { found = candidate; break; }
        }
    }
    // Level 3: scan the class list for a suffix match that carries
    // the marker method.
    if (!found && markerSelector) {
        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        for (unsigned int i = 0; i < count && !found; i++) {
            NSString *className = NSStringFromClass(classes[i]);
            if ([className hasSuffix:name] && verifies(classes[i])) {
                found = classes[i];
            }
        }
        free(classes);
    }
    if (found) {
        @synchronized (cache) { cache[cacheKey] = found; }
    }
    return found;
}

@implementation BoxSharedUtils

+ (NSString *)hostBundleIdentifier {
    // Runtime read: Debug builds carry a team suffix on the bundle ID.
    return boxHostBundleIdValue ?: (boxHostBundle ?: NSBundle.mainBundle).bundleIdentifier;
}

+ (NSString *)teamIdentifier {
    // A failed lookup must not be cached for the process lifetime (the
    // old dispatch_once froze a transient nil, after which every guest
    // keychain group was built from a missing team ID).
    static NSString *ans = nil;
    @synchronized (self) {
        if (ans) {
            return ans;
        }
        NSString *found = nil;
#if !TARGET_OS_SIMULATOR
        void *taskSelf = SecTaskCreateFromSelf(NULL);
        if (taskSelf) {
            CFErrorRef error = NULL;
            // Primary: prefix of application-identifier ("<teamID>.<bundleID>").
            CFTypeRef appId = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
            if (error) {
                CFRelease(error);
                error = NULL;
            }
            if (appId && CFGetTypeID(appId) == CFStringGetTypeID()) {
                NSString *appIdString = (__bridge NSString *)appId;
                NSRange dot = [appIdString rangeOfString:@"."];
                if (dot.location != NSNotFound && dot.location > 0) {
                    found = [appIdString substringToIndex:dot.location];
                }
            }
            if (appId) CFRelease(appId);
            if (!found) {
                CFTypeRef cfans = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("com.apple.developer.team-identifier"), &error);
                if (error) {
                    CFRelease(error);
                    error = NULL;
                }
                if (cfans && CFGetTypeID(cfans) == CFStringGetTypeID()) {
                    found = [(__bridge NSString *)cfans copy];
                }
                if (cfans) CFRelease(cfans);
            }
            CFRelease(taskSelf);
        }
#endif
        if (!found) {
            // Backup from upstream: read the bundle seed ID off a temp
            // keychain item's access group.
            NSString *tempAccountName = @"bundleSeedID";
            NSDictionary *query = @{
                (__bridge NSString *)kSecClass : (__bridge NSString *)kSecClassGenericPassword,
                (__bridge NSString *)kSecAttrAccount : tempAccountName,
                (__bridge NSString *)kSecAttrService : @"",
                (__bridge NSString *)kSecReturnAttributes: (__bridge NSNumber *)kCFBooleanTrue,
            };
            CFDictionaryRef result = nil;
            OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
            if (status == errSecItemNotFound)
                status = SecItemAdd((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
            if (status == errSecSuccess && result) {
                SecItemDelete((__bridge CFDictionaryRef)query); // remove temp item
                NSDictionary *dict = (__bridge_transfer NSDictionary *)result;
                id accessGroup = [dict isKindOfClass:NSDictionary.class]
                    ? dict[(__bridge NSString *)kSecAttrAccessGroup] : nil;
                if ([accessGroup isKindOfClass:NSString.class]) {
                    found = [(NSString *)accessGroup componentsSeparatedByString:@"."].firstObject;
                }
            } else if (result) {
                CFRelease(result);
            }
        }
        if (found.length) {
            ans = [found copy];
        }
        return ans;
    }
}

+ (BOOL)relaunchSelfWithClassicMode:(NSUInteger)classicMode {
    NSString *hostBundleId = [self hostBundleIdentifier];
    if (!hostBundleId) {
        return NO;
    }
    Class openConfigClass = BoxResolvePrivateClass(
        @"LSOpenConfiguration", @selector(setFrontBoardOptions:));
    if (!openConfigClass) return NO;
    _LSOpenConfiguration *configuration = [[openConfigClass alloc] init];
    if (classicMode) {
        NSMutableDictionary *dict = [NSMutableDictionary new];
        dict[FBSOpenApplicationOptionKeyActivateAsClassic] = @(classicMode);
        configuration.frontBoardOptions = dict;
    }
    Class workspaceClass = BoxResolvePrivateClass(
        @"LSApplicationWorkspace", @selector(defaultWorkspace));
    LSApplicationWorkspace *workspace = [workspaceClass defaultWorkspace];
    if (!workspace) {
        return NO;
    }
    // One attempt at a time. The old shape fired two openApplication calls
    // back to back and SIGKILLed from either completion, success or not:
    // the process died before FrontBoard brought the new instance up, which
    // reads as a crash and can leave no Seal UI at all. Now: kill only
    // after a successful relaunch (brief delay so the new instance is
    // frontmost), retry once on failure, then exit cleanly — the selection
    // already points at the host UI, so tapping Seal lands on Seal.
    __block int attempts = 0;
    __block void (^attempt)(void);
    void (^die)(void) = ^{
        __asm__ __volatile__ (
                              "mov x0, #31\n"
                              "mov x16, #26\n"
                              "svc #0x80"
                              );
        raise(SIGKILL);
    };
    attempt = ^{
        attempts++;
        __block BOOL settled = NO;
        void (^settle)(BOOL, NSError *) = ^(BOOL success, NSError *error) {
            if (settled) return;
            settled = YES;
            NSString *boxRoot = BoxStorageRootPath();
            if (boxRoot) {
                NSString *path = [boxRoot stringByAppendingPathComponent:@"box.log"];
                BoxAppendLogLine(path, [NSString stringWithFormat:
                    @"%@ pid=%d relaunch attempt=%d success=%d error=%@\n",
                    NSDate.date, getpid(), attempts, success, error]);
            }
            if (success) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), die);
            } else if (attempts < 2) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), attempt);
            } else {
                exit(0);
            }
        };
        [workspace openApplicationWithBundleIdentifier:hostBundleId
                                         configuration:configuration
                                     completionHandler:^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{ settle(success, error); });
        }];
        // The completion may never fire; without a watchdog the guest
        // hangs on the home tap with no landing and no retry. A timeout
        // counts as a failed attempt (retry once, then clean exit to
        // the home screen with the ui selection already written); a
        // late completion after the timeout is ignored by `settled`,
        // so it cannot kill a process that already recovered.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!settled) {
                settle(NO, [NSError errorWithDomain:@"BoxRelaunch" code:-1
                    userInfo:@{NSLocalizedDescriptionKey:
                        @"relaunch completion timed out"}]);
            }
        });
    };
    attempt();
    return YES;
}

+ (BOOL)launchGuestAppWithURL:(NSURL *)url {
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if (![components.scheme isEqualToString:@"seal"] ||
        ![components.host isEqualToString:@"box-launch"]) {
        return NO;
    }

    NSString *appId = nil;
    NSString *containerId = nil;
    NSString *openUrl = nil;
    for (NSURLQueryItem *queryItem in components.queryItems) {
        if ([queryItem.name isEqualToString:@"app-id"]) {
            appId = queryItem.value;
        } else if ([queryItem.name isEqualToString:@"container-id"]) {
            containerId = queryItem.value;
        } else if ([queryItem.name isEqualToString:@"open-url"] && queryItem.value) {
            NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:queryItem.value options:0];
            if (decodedData) {
                openUrl = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
            }
        }
    }
    if (!appId.length) {
        return NO;
    }
    return BoxLaunchGuestApp(appId, containerId, openUrl);
}

@end
