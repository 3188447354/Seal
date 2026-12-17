// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCSandbox.m
//  沙盒扩展获取（只走 hotd0g）+ 微信数据容器定位。
//  移植自 WCLab（huami1314/WCLab，GPL-3.0-only）Sources/Core/WCSandbox.m。
//  Seal 适配：剥掉旧通道 / App Group / 外部 Token / 选中容器 /
//  无头自检；mmexpt 全树扫描只保留命中收集（去掉目录树文本导出）。
//

#import "WCSandbox.h"
#import "WCLSDatabase.h"
#import "WCHotd0g.h"

#include <dlfcn.h>
#include <objc/message.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <dirent.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

static void WCSandboxLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void WCSandboxLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSLog(@"[WCSandbox] %@", message);
}

#pragma mark - 授权（hotd0g 唯一通道）

/// 巨魔装包签了 no-sandbox 这类越沙盒 entitlement 后，进程不走沙盒扩展
/// 也能直接读写别的容器。这个哨兵 handle 表示「本来就有权限，没有扩展可释放」。
#define WC_DIRECT_HANDLE INT64_MAX

/// 目标路径现在是不是就能直接打开。能打开说明已在沙盒之外（巨魔越沙盒装包）；
/// 自签名下跨容器会 EPERM，返回 NO 让上层走 hotd0g。只认真正成功。
static BOOL WCDirectlyAccessible(NSString *path) {
    if (!path.length) return NO;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd >= 0) { close(fd); return YES; }
    if (errno == ENOTDIR) return access(path.fileSystemRepresentation, R_OK) == 0;
    return NO;
}

static BOOL WCTargetOpens(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) { close(fd); return YES; }
    return errno != EPERM;
}

int64_t WCGrantAccess(NSString *path, NSString *_Nullable *_Nullable method) {
    if (method) *method = nil;
    if (!path.length) {
        if (method) *method = @"hotd0g-unavailable: empty path";
        return -1;
    }
    if (WCDirectlyAccessible(path)) {
        if (method) *method = @"ok (direct, outside the sandbox)";
        return WC_DIRECT_HANDLE;
    }
    NSString *hotMethod = nil;
    int64_t handle = WCHotd0gGrant(path, &hotMethod);
    if (handle >= 0 && WCTargetOpens(path)) {
        if (method) *method = @"ok";
        return handle;
    }
    if (handle >= 0) {
        WCHotd0gRelease(handle);
        hotMethod = @"hotd0g-unavailable: token does not open target";
    }
    if (method) *method = hotMethod ?: @"hotd0g-unavailable: grant failed";
    return -1;
}

void WCReleaseAccess(int64_t handle) {
    if (handle < 0 || handle == WC_DIRECT_HANDLE) return;
    WCHotd0gRelease(handle);
}

#pragma mark - 缓存锁定与进程检测

BOOL WCSetCacheFilesLocked(NSString *dir, BOOL locked) {
    if (!dir.length) return NO;
    BOOL ok = YES;
    for (NSString *name in @[@"exptappkey.cache", @"exptappitem.cache"]) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) != 0) { ok = NO; continue; }
        u_int32_t flags = locked ? (info.st_flags | UF_IMMUTABLE) : (info.st_flags & ~UF_IMMUTABLE);
        if (flags != info.st_flags && chflags(path.fileSystemRepresentation, flags) != 0) ok = NO;
    }
    return ok;
}

BOOL WCCacheFilesLocked(NSString *dir) {
    if (!dir.length) return NO;
    for (NSString *name in @[@"exptappkey.cache", @"exptappitem.cache"]) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        struct stat info;
        if (lstat(path.fileSystemRepresentation, &info) == 0 &&
            (info.st_flags & UF_IMMUTABLE) != 0) return YES;
    }
    return NO;
}

BOOL WCProcessIsRunning(NSString *name) {
    if (!name.length) return NO;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return NO;
    NSMutableData *buffer = [NSMutableData dataWithLength:size];
    if (sysctl(mib, 4, buffer.mutableBytes, &size, NULL, 0) != 0) return NO;
    struct kinfo_proc *procs = (struct kinfo_proc *)buffer.mutableBytes;
    size_t count = size / sizeof(struct kinfo_proc);
    const char *target = name.UTF8String;
    for (size_t i = 0; i < count; i++) {
        const char *comm = procs[i].kp_proc.p_comm;
        if (comm && strcmp(comm, target) == 0) return YES;
    }
    return NO;
}

#pragma mark - mmexpt 定位

static BOOL WCEntryIsDir(NSString *full, struct dirent *entry) {
    if (entry->d_type == DT_DIR) return YES;
    if (entry->d_type == DT_LNK || entry->d_type == DT_REG) return NO;
    struct stat st;
    return lstat(full.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode);
}

static BOOL WCDirExists(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode);
}

/// account 本身带 mmexpt 就返回它；否则再往下看一层，返回所有 <子目录>/mmexpt。
/// 新版微信是 Library/WechatPrivate/<账号哈希>/mmexpt，多账号时这一层下面有多个哈希目录，要全部收集。
static NSArray<NSString *> *WCExptInAccountDir(NSString *account, NSUInteger *budget) {
    if (WCDirExists([account stringByAppendingPathComponent:@"mmexpt"])) {
        return @[[account stringByAppendingPathComponent:@"mmexpt"]];
    }
    if (*budget == 0) return @[];
    DIR *dir = opendir(account.fileSystemRepresentation);
    if (!dir) return @[];
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    struct dirent *entry;
    NSUInteger seen = 0;
    while ((entry = readdir(dir)) != NULL && seen < 200) {
        const char *raw = entry->d_name;
        if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;
        seen++;
        NSString *name = [NSString stringWithUTF8String:raw];
        if (!name.length) continue;
        NSString *child = [account stringByAppendingPathComponent:name];
        if (!WCEntryIsDir(child, entry)) continue;
        (*budget)--;
        if (WCDirExists([child stringByAppendingPathComponent:@"mmexpt"])) {
            [found addObject:[child stringByAppendingPathComponent:@"mmexpt"]];
        }
        if (*budget == 0) break;
    }
    closedir(dir);
    return found;
}

/// 微信的实验缓存在 <容器>/Library/Caches/<账号哈希>/mmexpt/ 一类结构下。
/// 按实际结构定点找：先看账号目录下的 mmexpt，再看一层里有没有 mmexpt，
/// 全程只读目录项，不碰文件内容。
static NSArray<NSString *> *WCTargetedExptSearch(NSString *container, NSMutableString *log) {
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    NSArray<NSString *> *bases = @[@"Library/Caches", @"Documents", @"Library", @"SystemData", @"tmp"];
    NSUInteger budget = 800;

    for (NSString *relative in bases) {
        NSString *base = [container stringByAppendingPathComponent:relative];
        DIR *dir = opendir(base.fileSystemRepresentation);
        if (!dir) {
            [log appendFormat:@"targeted search %@: can't open, errno=%d (%s)\n",
             relative, errno, strerror(errno)];
            continue;
        }
        NSUInteger seen = 0, hits = 0;
        struct dirent *entry;
        while ((entry = readdir(dir)) != NULL && seen < 8000) {
            const char *raw = entry->d_name;
            if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;
            seen++;
            NSString *name = [NSString stringWithUTF8String:raw];
            if (!name.length) continue;
            NSString *full = [base stringByAppendingPathComponent:name];
            if (!WCEntryIsDir(full, entry)) continue;

            if ([name isEqualToString:@"mmexpt"]) {
                if (![found containsObject:full]) [found addObject:full];
                hits++;
                continue;
            }
            for (NSString *nested in WCExptInAccountDir(full, &budget)) {
                if ([found containsObject:nested]) continue;
                [found addObject:nested];
                hits++;
            }
        }
        closedir(dir);
        [log appendFormat:@"targeted search %@: %lu entries checked, %lu hits\n",
         relative, (unsigned long)seen, (unsigned long)hits];
    }
    return found;
}

/// 定点搜索没命中时的全树兜底：有界递归找名为 mmexpt 的目录。
typedef struct {
    NSMutableArray<NSString *> *exptDirs;
    NSUInteger budget;
    NSUInteger visited;
    NSTimeInterval deadline;
    BOOL timedOut;
    BOOL budgetHit;
} WCTreeScan;

static const int kMaxDepth = 12;

static void WCScanTree(WCTreeScan *s, NSString *dir, int depth) {
    if (s->timedOut || s->budgetHit) return;
    if (depth > kMaxDepth) return;

    DIR *d = opendir(dir.fileSystemRepresentation);
    if (!d) return;

    struct dirent *entry;
    while ((entry = readdir(d)) != NULL) {
        if (s->timedOut || s->budgetHit) break;
        const char *raw = entry->d_name;
        if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;

        if (s->budget == 0) { s->budgetHit = YES; break; }
        s->budget--;
        s->visited++;
        if ((s->visited & 2047) == 0 &&
            NSProcessInfo.processInfo.systemUptime > s->deadline) {
            s->timedOut = YES;
            break;
        }

        NSString *name = [NSString stringWithUTF8String:raw];
        if (!name.length) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];

        BOOL isDir = NO, isLink = NO;
        if (entry->d_type == DT_DIR) {
            isDir = YES;
        } else if (entry->d_type == DT_LNK) {
            isLink = YES;
        } else if (entry->d_type == DT_UNKNOWN) {
            struct stat st;
            if (lstat(full.fileSystemRepresentation, &st) == 0) {
                isDir = S_ISDIR(st.st_mode);
                isLink = S_ISLNK(st.st_mode);
            }
        }

        if (isDir && [name isEqualToString:@"mmexpt"]) {
            [s->exptDirs addObject:full];
            continue;
        }
        if (isDir && !isLink) WCScanTree(s, full, depth + 1);
    }
    closedir(d);
}

NSArray<NSString *> *WCExptDirectoriesInContainer(NSString *container, NSString *_Nullable *_Nullable diagnostic) {
    NSMutableString *log = [NSMutableString string];
    if (!container.length) {
        if (diagnostic) *diagnostic = @"no WeChat container specified";
        return @[];
    }

    NSString *method = nil;
    int64_t token = WCGrantAccess(container, &method);
    [log appendFormat:@"grant container root: %@\n", method ?: @"(nil)"];
    if (token < 0) {
        if (diagnostic) *diagnostic = log;
        return @[];
    }

    NSArray<NSString *> *targeted = WCTargetedExptSearch(container, log);
    if (targeted.count) {
        NSArray<NSString *> *sorted = [targeted sortedArrayUsingSelector:@selector(compare:)];
        [log appendFormat:@"mmexpt found (%lu): %@\n", (unsigned long)sorted.count,
         [sorted componentsJoinedByString:@", "]];
        WCReleaseAccess(token);
        if (diagnostic) *diagnostic = log;
        return sorted;
    }

    WCTreeScan scan;
    scan.exptDirs = [NSMutableArray array];
    scan.budget = 2500000;
    scan.visited = 0;
    scan.deadline = NSProcessInfo.processInfo.systemUptime + 25.0;
    scan.timedOut = NO;
    scan.budgetHit = NO;
    WCScanTree(&scan, container, 0);
    [log appendFormat:@"tree scan: %lu entries visited, %lu mmexpt%@%@\n",
     (unsigned long)scan.visited, (unsigned long)scan.exptDirs.count,
     scan.timedOut ? @" (timed out, results may be incomplete)" : @"",
     scan.budgetHit ? @" (entry budget used up, results may be incomplete)" : @""];

    NSArray<NSString *> *result = [scan.exptDirs sortedArrayUsingSelector:@selector(compare:)];
    WCReleaseAccess(token);
    if (diagnostic) *diagnostic = log;
    return result;
}

#pragma mark - 多开：枚举所有微信

@implementation WCWeChatApp
@end

static NSString *_Nullable WCProxyString(id proxy, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!proxy || ![proxy respondsToSelector:sel]) return nil;
    id value = ((id (*)(id, SEL))objc_msgSend)(proxy, sel);
    if ([value isKindOfClass:NSURL.class]) return ((NSURL *)value).path;
    if ([value isKindOfClass:NSString.class]) return value;
    return nil;
}

static NSString *_Nullable WCNormalizedPath(NSString *_Nullable path) {
    return [path hasPrefix:@"/var/"] ? [@"/private" stringByAppendingString:path] : path;
}

/// 按安装包认微信：目录是 WeChat.app 或可执行文件叫 WeChat。不看 Bundle ID 和名字，
/// 改了 ID 的多开也认得出，微信输入法、企业微信、Seal 自己不会混进来。
static BOOL WCIsWeChatPackage(NSString *_Nullable bundlePath, NSString *_Nullable executable) {
    return [bundlePath.lastPathComponent isEqualToString:@"WeChat.app"] || [executable isEqualToString:@"WeChat"];
}

/// 数据容器或安装包有一个已经不存在，就当已删除（数据库和 proxy 都可能还留着记录）。
static BOOL WCPathGone(NSString *_Nullable path) {
    struct stat info;
    return path.length && lstat(path.fileSystemRepresentation, &info) != 0 && errno == ENOENT;
}

/// 能不能直接把这个目录列出来。沙盒里列别的 App 容器根会被拦（返回 nil），
/// 巨魔越沙盒装包能列全部容器——用它判断走不走直接枚举。
static BOOL WCCanListDirectly(NSString *dir) {
    return [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL].count > 0;
}

/// 容器根的元数据 plist 里 MCMMetadataIdentifier 就是对应的 bundle id。
static NSString *_Nullable WCContainerBundleID(NSString *containerPath) {
    NSString *plist = [containerPath stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
    id ident = [NSDictionary dictionaryWithContentsOfFile:plist][@"MCMMetadataIdentifier"];
    return [ident isKindOfClass:NSString.class] ? ident : nil;
}

/// 侧载版在枚举之前先拿到整棵容器树：没有它 LaunchServices / SpringBoardServices
/// 都返回 0，微信当然找不到。hotd0g 一条 grant 就够
/// （/private/var/mobile/Containers），拿到后整个子树都能直接 stat。
/// 这条扩展进程生命周期内保留（释放后列举能力随即消失），只申请一次。
static void WCEnsureContainerEscape(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 巨魔版本来就能直接列容器，别为它去连守护进程。
        if (WCCanListDirectly(@"/private/var/mobile/Containers/Data/Application")) return;
        NSString *method = nil;
        int64_t handle = WCHotd0gGrant(@"/private/var/mobile/Containers", &method);
        WCSandboxLog(@"container tree escape: %@", handle >= 0 ? @"ok" : (method ?: @"failed"));
        // handle 有意不释放：见上方说明。
    });
}

NSArray<WCWeChatApp *> *WCWeChatApps(void) {
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_LOCAL);
    NSMutableArray<WCWeChatApp *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    BOOL (^add)(NSString *_Nullable, NSString *_Nullable, NSString *_Nullable, NSString *_Nullable, NSString *_Nullable) =
        ^BOOL(NSString *bundleID, NSString *name, NSString *container, NSString *bundlePath, NSString *executable) {
        container = WCNormalizedPath(container);
        bundlePath = WCNormalizedPath(bundlePath);
        if (!bundleID.length || !container.length || [seen containsObject:container]) return NO;
        if (!WCIsWeChatPackage(bundlePath, executable)) return NO;
        if (WCPathGone(container) || WCPathGone(bundlePath)) return NO;
        [seen addObject:container];
        WCWeChatApp *app = [WCWeChatApp new];
        app.bundleID = bundleID;
        app.displayName = name ?: bundleID;
        app.containerPath = container;
        [result addObject:app];
        WCSandboxLog(@"WeChat %@ -> %@", bundleID, container.lastPathComponent);
        return YES;
    };
    BOOL (^addProxy)(id) = ^BOOL(id proxy) {
        return add(WCProxyString(proxy, @"bundleIdentifier") ?: WCProxyString(proxy, @"applicationIdentifier"),
                   WCProxyString(proxy, @"localizedName"),
                   WCProxyString(proxy, @"dataContainerURL"),
                   WCProxyString(proxy, @"bundleURL"),
                   WCProxyString(proxy, @"bundleExecutable"));
    };

    NSString *dataRoot = @"/private/var/mobile/Containers/Data/Application";
    NSString *bundleRoot = @"/private/var/containers/Bundle/Application";

    // 直接枚举容器目录：越沙盒安装能列，或者兜底拿到容器树逃逸之后也能列。
    NSArray<WCWeChatApp *> *(^directScan)(void) = ^NSArray<WCWeChatApp *> *{
        NSFileManager *fm = NSFileManager.defaultManager;
        NSMutableDictionary<NSString *, NSString *> *dataByID = [NSMutableDictionary dictionary];
        for (NSString *uuid in [fm contentsOfDirectoryAtPath:dataRoot error:NULL] ?: @[]) {
            NSString *container = [dataRoot stringByAppendingPathComponent:uuid];
            NSString *bid = WCContainerBundleID(container);
            if (bid.length && !dataByID[bid]) dataByID[bid] = container;
        }
        // 安装包根在 /private/var/containers 下，hotd0g 到不了；这种情况下只按数据
        // 容器的特征认微信——容器本身已经读得到了。
        if (!WCCanListDirectly(bundleRoot)) {
            // 别的容器的 metadata plist 读不到（沙盒只放行目录列举），所以按微信自己
            // 的特征目录认容器：新版是 Library/WechatPrivate，旧版是 Documents/mmdatastorage。
            for (NSString *uuid in [fm contentsOfDirectoryAtPath:dataRoot error:NULL] ?: @[]) {
                NSString *container = [dataRoot stringByAppendingPathComponent:uuid];
                struct stat info;
                BOOL isWeChat =
                    lstat([[container stringByAppendingPathComponent:@"Library/WechatPrivate"] fileSystemRepresentation], &info) == 0 ||
                    lstat([[container stringByAppendingPathComponent:@"Documents/mmdatastorage"] fileSystemRepresentation], &info) == 0;
                if (!isWeChat || [seen containsObject:container]) continue;
                NSString *bid = WCContainerBundleID(container);
                if (!bid.length) {
                    for (NSString *candidate in dataByID) {
                        if ([dataByID[candidate] isEqualToString:container]) { bid = candidate; break; }
                    }
                }
                if (!bid.length) bid = @"com.tencent.xin";
                [seen addObject:container];
                WCWeChatApp *app = [WCWeChatApp new];
                app.bundleID = bid;
                app.displayName = bid;
                app.containerPath = container;
                [result addObject:app];
                WCSandboxLog(@"WeChat %@ -> %@ (by container marker)", bid, container.lastPathComponent);
            }
            WCSandboxLog(@"containers matched by marker: %lu WeChat", (unsigned long)result.count);
            [result sortUsingComparator:^NSComparisonResult(WCWeChatApp *a, WCWeChatApp *b) {
                return [a.bundleID compare:b.bundleID];
            }];
            return result;
        }
        // 遍历安装包容器，挑出微信的 .app，配上它的数据容器。
        for (NSString *uuid in [fm contentsOfDirectoryAtPath:bundleRoot error:NULL] ?: @[]) {
            NSString *bundleContainer = [bundleRoot stringByAppendingPathComponent:uuid];
            NSString *appPath = nil, *executable = nil, *name = nil;
            NSString *bid = WCContainerBundleID(bundleContainer);
            for (NSString *entry in [fm contentsOfDirectoryAtPath:bundleContainer error:NULL] ?: @[]) {
                if (![entry.pathExtension isEqualToString:@"app"]) continue;
                appPath = [bundleContainer stringByAppendingPathComponent:entry];
                NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                                      [appPath stringByAppendingPathComponent:@"Info.plist"]];
                executable = info[@"CFBundleExecutable"];
                name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
                if (!bid.length) bid = info[@"CFBundleIdentifier"];
                break;
            }
            if (!WCIsWeChatPackage(appPath, executable)) continue;
            add(bid, name, bid.length ? dataByID[bid] : nil, appPath, executable);
        }
        WCSandboxLog(@"containers listed directly: %lu WeChat (outside the sandbox)", (unsigned long)result.count);
        [result sortUsingComparator:^NSComparisonResult(WCWeChatApp *a, WCWeChatApp *b) {
            return [a.bundleID compare:b.bundleID];
        }];
        return result;
    };

    // 能直接列就直接列（巨魔），否则先走 LaunchServices /
    // SpringBoardServices / LS 数据库；三条都空才去申请容器树逃逸兜底。
    if (WCCanListDirectly(dataRoot)) {
        directScan();
        WCSandboxLog(@"listing took %.2fs", NSProcessInfo.processInfo.systemUptime - began);
        return result;
    }

    // 1. LaunchServices 列出全部已装 App。
    NSArray *proxies = nil;
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = workspaceClass ? ((id (*)(id, SEL))objc_msgSend)(workspaceClass, NSSelectorFromString(@"defaultWorkspace")) : nil;
    for (NSString *name in @[@"allInstalledApplications", @"allApplications"]) {
        SEL sel = NSSelectorFromString(name);
        if (workspace && [workspace respondsToSelector:sel]) {
            proxies = ((id (*)(id, SEL))objc_msgSend)(workspace, sel);
            if (proxies.count > 1) break;
        }
    }
    if (proxies.count > 1) {
        for (id proxy in proxies) addProxy(proxy);
    }
    WCSandboxLog(@"LaunchServices listed %lu apps, %lu of them WeChat",
                 (unsigned long)proxies.count, (unsigned long)result.count);

    // 2. 列不出来时用 SpringBoardServices 拿桌面上所有 Bundle ID，再逐个要 proxy。删掉的 App 不在桌面上。
    if (proxies.count <= 1) {
        void *sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY | RTLD_LOCAL);
        CFArrayRef (*copyIDs)(BOOL, BOOL) = sbs ? (CFArrayRef (*)(BOOL, BOOL))dlsym(sbs, "SBSCopyApplicationDisplayIdentifiers") : NULL;
        NSArray *identifiers = copyIDs ? CFBridgingRelease(copyIDs(NO, NO)) : nil;
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        SEL sel = NSSelectorFromString(@"applicationProxyForIdentifier:");
        NSUInteger before = result.count;
        if ([identifiers isKindOfClass:NSArray.class] && proxyClass && [proxyClass respondsToSelector:sel]) {
            for (NSString *identifier in identifiers) {
                if (![identifier isKindOfClass:NSString.class]) continue;
                addProxy(((id (*)(id, SEL, NSString *))objc_msgSend)(proxyClass, sel, identifier));
            }
        }
        WCSandboxLog(@"SpringBoardServices listed %lu bundle IDs, %lu of them WeChat",
                     (unsigned long)([identifiers isKindOfClass:NSArray.class] ? identifiers.count : 0),
                     (unsigned long)(result.count - before));
    }

    // 3. 前两种都拿不到时，直接读 LaunchServices 数据库（GestaltX 的做法）。
    if (!result.count) {
        NSArray<WCLSApp *> *database = WCLaunchServicesApps();
        for (WCLSApp *app in database) add(app.bundleID, app.name, app.container, app.bundlePath, app.bundleName);
        WCSandboxLog(@"LaunchServices database: %lu apps, %lu of them WeChat",
                     (unsigned long)database.count, (unsigned long)result.count);
    }

    [result sortUsingComparator:^NSComparisonResult(WCWeChatApp *a, WCWeChatApp *b) {
        return [a.bundleID compare:b.bundleID];
    }];
    if (!result.count) {
        WCEnsureContainerEscape();
        if (WCCanListDirectly(dataRoot)) directScan();
    }
    [result sortUsingComparator:^NSComparisonResult(WCWeChatApp *a, WCWeChatApp *b) {
        return [a.bundleID compare:b.bundleID];
    }];
    WCSandboxLog(@"listing took %.2fs", NSProcessInfo.processInfo.systemUptime - began);
    return result;
}
