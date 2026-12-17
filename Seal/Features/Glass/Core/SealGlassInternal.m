// SPDX-License-Identifier: GPL-3.0
//
//  SealGlassInternal.m
//  容器定位移植自 GlassForSlabs（VincentGan260/GlassForSlabs，GPL-3.0）
//  Sources/ObjC/ZBBackend.m 的定位子集与文件辅助；文件辅助另含
//  ZBStoreCommon.m 的 ZBWritePreserve。Seal 适配：grant 统一走 hotd0g，
//  剥掉旧通道路由、App Group、inode 扫描与调试日志落盘；
//  定位兜底改走已移植的 LaunchServices 数据库（WCLSDatabase）。
//

#import "SealGlassInternal.h"
#import "WCSandbox.h"
#import "WCLSDatabase.h"

#import <objc/message.h>
#import <dlfcn.h>
// iPhoneOS SDK 不带 xpc/xpc.h，xpc_string_create 也不在 libSystem 桩表里，
// 直接声明调用会链接失败；dlsym 动态取（xpc_object_t 已由 Foundation 定义）。
static xpc_object_t SGXPCStringCreate(const char *value) {
    typedef xpc_object_t (*fn)(const char *);
    static fn impl;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ impl = (fn)dlsym(RTLD_DEFAULT, "xpc_string_create"); });
    return impl ? impl(value) : NULL;
}
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <string.h>

static NSString *SGNormalizePath(NSString *_Nullable path) {
    if (![path isKindOfClass:NSString.class] || !path.length) return @"";
    if ([path isEqualToString:@"/var"]) return @"/private/var";
    if ([path hasPrefix:@"/var/"]) return [@"/private" stringByAppendingString:path];
    return path;
}

BOOL SGIsWellFormedBundleID(NSString *_Nullable bundleID) {
    if (![bundleID isKindOfClass:NSString.class]) return NO;
    if (bundleID.length < 3 || bundleID.length > 255) return NO;
    if (![bundleID containsString:@"."]) return NO;
    if ([bundleID hasPrefix:@"."] || [bundleID hasSuffix:@"."]) return NO;
    NSCharacterSet *set = [NSCharacterSet characterSetWithCharactersInString:
                           @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._"];
    return [bundleID rangeOfCharacterFromSet:set.invertedSet].location == NSNotFound;
}

#pragma mark - 签名标识

NSString *_Nullable SGApplicationIdentifier(void) {
    static NSString *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
        if (!security) return;
        typedef void *(*create_fn)(CFAllocatorRef);
        typedef CFTypeRef (*copy_fn)(void *, CFStringRef, CFErrorRef *);
        create_fn createTask = (create_fn)dlsym(security, "SecTaskCreateFromSelf");
        copy_fn copyValue = (copy_fn)dlsym(security, "SecTaskCopyValueForEntitlement");
        if (createTask && copyValue) {
            void *task = createTask(kCFAllocatorDefault);
            if (task) {
                CFTypeRef raw = copyValue(task, CFSTR("application-identifier"), NULL);
                id value = CFBridgingRelease(raw);
                if ([value isKindOfClass:NSString.class] && [value length]) cached = value;
                CFRelease(task);
            }
        }
        dlclose(security);
    });
    return cached;
}

NSString *_Nullable SGSignatureDiagnostic(void) {
    NSString *appID = SGApplicationIdentifier();
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    if (!appID.length) {
        return @"application-identifier: missing from the effective signature";
    }
    if ([appID containsString:@"*"]) {
        return @"application-identifier: wildcard form is not supported";
    }
    if (bundleID.length && ![appID isEqualToString:bundleID] &&
        ![appID hasSuffix:[@"." stringByAppendingString:bundleID]]) {
        return [NSString stringWithFormat:@"application-identifier: does not match bundle %@", bundleID];
    }
    return nil;
}

#pragma mark - 文件辅助

NSString *SGBackupRoot(void) {
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *root = [docs stringByAppendingPathComponent:@"Backups/SealGlass"];
    [NSFileManager.defaultManager createDirectoryAtPath:root
                            withIntermediateDirectories:YES attributes:nil error:nil];
    return root;
}

static NSString *SGLastFileErrorText;

NSString *_Nullable SGLastFileError(void) { return SGLastFileErrorText; }

static void SGRecordFileError(NSString *step, NSString *path, int code) {
    SGLastFileErrorText = [NSString stringWithFormat:@"%@ %@ failed: errno=%d (%s)",
                           step, path.lastPathComponent ?: @"?", code, strerror(code)];
}

NSString *SGFileStateDescription(NSString *path) {
    struct stat st;
    if (lstat(SGNormalizePath(path).fileSystemRepresentation, &st) != 0) {
        return [NSString stringWithFormat:@"missing (errno=%d %s)", errno, strerror(errno)];
    }
    return [NSString stringWithFormat:@"exists size=%lld mode=%03o flags=0x%x%@%@",
            (long long)st.st_size, (unsigned)(st.st_mode & 0777), (unsigned)st.st_flags,
            (st.st_flags & UF_IMMUTABLE) ? @" UF_IMMUTABLE" : @"",
            (st.st_flags & SF_IMMUTABLE) ? @" SF_IMMUTABLE" : @""];
}

NSData *_Nullable SGReadData(NSString *path) {
    int fd = open(SGNormalizePath(path).fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) { SGRecordFileError(@"read open", path, errno); return nil; }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        SGRecordFileError(@"read stat", path, errno);
        close(fd);
        return nil;
    }
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)MAX(st.st_size, 0)];
    uint8_t *buf = data.mutableBytes;
    NSUInteger want = data.length, got = 0;
    while (got < want) {
        ssize_t n = read(fd, buf + got, want - got);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        got += (NSUInteger)n;
    }
    close(fd);
    data.length = got;
    return data;
}

BOOL SGWriteData(NSString *path, NSData *data) {
    NSString *p = SGNormalizePath(path);
    int fd = open(p.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) { SGRecordFileError(@"write open", p, errno); return NO; }
    const uint8_t *bytes = data.bytes;
    NSUInteger remaining = data.length;
    while (remaining > 0) {
        ssize_t w = write(fd, bytes, remaining);
        if (w < 0) {
            if (errno == EINTR) continue;
            SGRecordFileError(@"write", p, errno);
            close(fd);
            return NO;
        }
        if (w == 0) { SGRecordFileError(@"write", p, EIO); close(fd); return NO; }
        bytes += w;
        remaining -= (NSUInteger)w;
    }
    fsync(fd);
    close(fd);
    return YES;
}

/// 冻结/解冻单个文件：UF_IMMUTABLE + chmod 0444 / 0 + 0644。
/// 只用 UF_IMMUTABLE，SF_IMMUTABLE 普通 App 清不掉，会导致之后还原失败。
static BOOL SGSetFrozen(NSString *path, BOOL frozen) {
    NSString *p = SGNormalizePath(path);
    struct stat st;
    if (lstat(p.fileSystemRepresentation, &st) != 0) return NO;
    BOOL isDirectory = S_ISDIR(st.st_mode);
    if (frozen) {
        chmod(p.fileSystemRepresentation, isDirectory ? 0555 : 0444);
        if (chflags(p.fileSystemRepresentation, UF_IMMUTABLE) != 0) {
            int fd = open(p.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
            if (fd >= 0) { fchflags(fd, UF_IMMUTABLE); close(fd); }
        }
        lstat(p.fileSystemRepresentation, &st);
        return (st.st_flags & UF_IMMUTABLE) != 0;
    }
    if (chflags(p.fileSystemRepresentation, 0) != 0) {
        int fd = open(p.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
        if (fd >= 0) { fchflags(fd, 0); close(fd); }
    }
    // 目录解冻必须带执行位，否则解冻完反而进不去。
    chmod(p.fileSystemRepresentation, isDirectory ? 0755 : 0644);
    lstat(p.fileSystemRepresentation, &st);
    return (st.st_flags & UF_IMMUTABLE) == 0 && (st.st_mode & 0222) != 0;
}

BOOL SGWritePreserve(NSString *path, NSData *data) {
    NSString *p = SGNormalizePath(path);
    struct stat st;
    BOOL had = (lstat(p.fileSystemRepresentation, &st) == 0);
    if (had && ((st.st_flags & (UF_IMMUTABLE | SF_IMMUTABLE)) || !(st.st_mode & 0222))) {
        // 写后锁定（UF_IMMUTABLE / 只读）是二次写入失败的常见形态：
        // 先解冻目标文件，解不掉也继续尝试并把状态记进错误文本。
        if (!SGSetFrozen(p, NO)) {
            SGLastFileErrorText = [NSString stringWithFormat:
                @"unfreeze %@ failed: %@", p.lastPathComponent, SGFileStateDescription(p)];
        }
        if (lstat(p.fileSystemRepresentation, &st) != 0) {
            SGRecordFileError(@"stat after unfreeze", p, errno);
            return NO;
        }
    }
    // 父目录被冻结时临时文件建不出来、rename 也落不了地，同样先解冻。
    NSString *parent = p.stringByDeletingLastPathComponent;
    struct stat parentStat;
    if (lstat(parent.fileSystemRepresentation, &parentStat) == 0 &&
        ((parentStat.st_flags & (UF_IMMUTABLE | SF_IMMUTABLE)) || !(parentStat.st_mode & 0222))) {
        if (!SGSetFrozen(parent, NO)) {
            SGLastFileErrorText = [NSString stringWithFormat:
                @"unfreeze parent dir of %@ failed: %@",
                p.lastPathComponent, SGFileStateDescription(parent)];
        }
    }
    mode_t mode = had ? (st.st_mode & 0777) : 0644;
    if ((mode & 0222) == 0) mode |= 0200;
    NSString *tmp = [[p stringByDeletingLastPathComponent] stringByAppendingPathComponent:
                     [NSString stringWithFormat:@".%@.sealtmp", p.lastPathComponent]];
    int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode);
    if (fd >= 0) {
        const uint8_t *ptr = data.bytes;
        NSUInteger rem = data.length;
        BOOL ok = YES;
        while (rem > 0) {
            ssize_t w = write(fd, ptr, rem);
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = NO;
                break;
            }
            if (w == 0) { ok = NO; break; }
            ptr += w;
            rem -= (NSUInteger)w;
        }
        if (ok) fsync(fd);
        close(fd);
        if (ok && rename(tmp.fileSystemRepresentation, p.fileSystemRepresentation) == 0) return YES;
        if (ok) SGRecordFileError(@"rename over", p, errno);
        unlink(tmp.fileSystemRepresentation);
    } else {
        SGRecordFileError(@"create temp in parent dir of", p, errno);
    }
    return SGWriteData(p, data);
}

BOOL SGFileExists(NSString *path) {
    struct stat st;
    return lstat(SGNormalizePath(path).fileSystemRepresentation, &st) == 0;
}

SealGlassResult *SGMakeResult(BOOL ok, NSString *message, NSString *_Nullable diagnostic, NSNumber *_Nullable enabled) {
    SealGlassResult *result = [SealGlassResult new];
    result.ok = ok;
    result.message = message ?: @"";
    result.diagnostic = diagnostic ?: @"";
    result.enabled = enabled;
    return result;
}

#pragma mark - 容器定位

static NSMutableDictionary<NSString *, NSString *> *SGContainerCache(void) {
    static NSMutableDictionary<NSString *, NSString *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

void SGInvalidateContainerCache(NSString *bundleID) {
    NSMutableDictionary<NSString *, NSString *> *cache = SGContainerCache();
    @synchronized (cache) { [cache removeObjectForKey:bundleID ?: @""]; }
}

void SGInvalidateContainerCacheForPath(NSString *containerPath) {
    if (!containerPath.length) return;
    NSString *normalized = SGNormalizePath(containerPath);
    NSMutableDictionary<NSString *, NSString *> *cache = SGContainerCache();
    @synchronized (cache) {
        NSMutableArray<NSString *> *stale = [NSMutableArray array];
        for (NSString *key in cache) {
            if ([SGNormalizePath(cache[key]) isEqualToString:normalized]) [stale addObject:key];
        }
        [cache removeObjectsForKeys:stale];
    }
}

NSString *_Nullable SGContainerMetadataIdentifier(NSString *containerPath) {
    if (!containerPath.length) return nil;
    NSString *metaPath = [SGNormalizePath(containerPath) stringByAppendingPathComponent:
                          @".com.apple.mobile_container_manager.metadata.plist"];
    NSData *data = SGReadData(metaPath);
    NSDictionary *meta = data.length
        ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil]
        : nil;
    if (![meta isKindOfClass:NSDictionary.class]) return nil;
    id identifier = meta[@"MCMMetadataIdentifier"];
    return [identifier isKindOfClass:NSString.class] && [identifier length] ? identifier : nil;
}

NSString *_Nullable SGAppVersionForBundleID(NSString *bundleID) {
    if (!SGIsWellFormedBundleID(bundleID)) return nil;
    dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_LOCAL);
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL sel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (!proxyClass || ![proxyClass respondsToSelector:sel]) return nil;
    id proxy = ((id (*)(id, SEL, NSString *))objc_msgSend)(proxyClass, sel, bundleID);
    if (!proxy) return nil;
    // 只认营销版本；bundleVersion 可能是构建号，拿它比门槛会误判放行。
    for (NSString *key in @[@"shortVersionString"]) {
        SEL getter = NSSelectorFromString(key);
        if (![proxy respondsToSelector:getter]) continue;
        id value = ((id (*)(id, SEL))objc_msgSend)(proxy, getter);
        if ([value isKindOfClass:NSString.class] && [value length]) return value;
    }
    return nil;
}

static BOOL SGIsDataContainerPath(NSString *path) {
    return [path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"] ||
           [path hasPrefix:@"/private/var/containers/Data/Application/"];
}

/// 容器列表扫描：grant 整棵 Data/Application 后逐个读 metadata 认 Bundle ID，
/// metadata 读不到时用容器内 <bundleID>.plist 偏好文件兜底。
static NSString *_Nullable SGContainerFromDirectScan(NSString *bundleID, NSString *_Nullable *_Nullable grantDiagnostic) {
    NSString *dataRoot = @"/private/var/mobile/Containers/Data/Application";
    NSString *method = nil;
    int64_t token = WCGrantAccess(dataRoot, &method);
    if (token < 0) {
        if (grantDiagnostic) *grantDiagnostic = method;
        return nil;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dataRoot error:nil];
    NSString *fallback = nil;
    NSString *found = nil;
    for (NSString *name in names ?: @[]) {
        if (![[NSUUID alloc] initWithUUIDString:name]) continue;
        NSString *container = [dataRoot stringByAppendingPathComponent:name];
        NSString *metaPath = [container stringByAppendingPathComponent:
                              @".com.apple.mobile_container_manager.metadata.plist"];
        NSData *data = SGReadData(metaPath);
        NSDictionary *meta = data.length
            ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil]
            : nil;
        if ([meta isKindOfClass:NSDictionary.class] &&
            [meta[@"MCMMetadataIdentifier"] isKindOfClass:NSString.class] &&
            [meta[@"MCMMetadataIdentifier"] isEqualToString:bundleID]) {
            found = container;
            break;
        }
        if (!fallback) {
            NSString *prefs = [container stringByAppendingPathComponent:
                               [NSString stringWithFormat:@"Library/Preferences/%@.plist", bundleID]];
            struct stat st;
            // 偏好文件同名只是兜底证据：metadata 读得到且登记的不是
            // 这个 Bundle ID 时，这个容器是别人的，绝不能拿它当目标
            // （写进去会报成功、真应用却没变）。
            BOOL metadataMismatch = [meta isKindOfClass:NSDictionary.class] &&
                [meta[@"MCMMetadataIdentifier"] isKindOfClass:NSString.class] &&
                ![meta[@"MCMMetadataIdentifier"] isEqualToString:bundleID];
            if (!metadataMismatch &&
                lstat(prefs.fileSystemRepresentation, &st) == 0) fallback = container;
        }
    }
    WCReleaseAccess(token);
    return found ?: fallback;
}

static NSString *_Nullable SGContainerFromProxy(NSString *bundleID) {
    dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_LOCAL);
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL sel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (!proxyClass || ![proxyClass respondsToSelector:sel]) return nil;
    id proxy = ((id (*)(id, SEL, NSString *))objc_msgSend)(proxyClass, sel, bundleID);
    if (!proxy) return nil;
    for (NSString *key in @[@"dataContainerURL", @"containerURL"]) {
        SEL getter = NSSelectorFromString(key);
        if (![proxy respondsToSelector:getter]) continue;
        id value = ((id (*)(id, SEL))objc_msgSend)(proxy, getter);
        NSString *path = nil;
        if ([value isKindOfClass:NSURL.class]) path = ((NSURL *)value).path;
        else if ([value isKindOfClass:NSString.class]) path = value;
        path = SGNormalizePath(path);
        if (SGIsDataContainerPath(path)) return path;
    }
    return nil;
}

typedef void *(*sg_q_create_fn)(void);
typedef void (*sg_q_set_class_fn)(void *, uint64_t);
typedef void (*sg_q_set_identifiers_fn)(void *, xpc_object_t);
typedef void (*sg_q_set_flags_fn)(void *, uint64_t);
typedef void *(*sg_q_get_one_fn)(void *);
typedef const char *(*sg_q_obj_path_fn)(void *);
typedef void (*sg_q_free_fn)(void *);

static NSString *_Nullable SGContainerFromQuery(NSString *bundleID) {
    void *mgr = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!mgr) return nil;
    sg_q_create_fn create = (sg_q_create_fn)dlsym(mgr, "container_query_create");
    sg_q_set_class_fn setClass = (sg_q_set_class_fn)dlsym(mgr, "container_query_set_class");
    sg_q_set_identifiers_fn setIDs = (sg_q_set_identifiers_fn)dlsym(mgr, "container_query_set_identifiers");
    sg_q_set_flags_fn setFlags = (sg_q_set_flags_fn)dlsym(mgr, "container_query_operation_set_flags");
    sg_q_get_one_fn getOne = (sg_q_get_one_fn)dlsym(mgr, "container_query_get_single_result");
    sg_q_obj_path_fn getPath = (sg_q_obj_path_fn)dlsym(mgr, "container_object_get_path");
    sg_q_free_fn freeQuery = (sg_q_free_fn)dlsym(mgr, "container_query_free");
    if (!create || !setClass || !setIDs || !setFlags || !getOne || !getPath || !freeQuery) {
        dlclose(mgr);
        return nil;
    }
    NSString *found = nil;
    for (uint64_t cls = 0; cls <= 32 && !found; ++cls) {
        void *q = create();
        if (!q) continue;
        setClass(q, cls);
        setIDs(q, SGXPCStringCreate(bundleID.UTF8String));
        setFlags(q, 0x100000000ULL);
        void *obj = getOne(q);
        const char *raw = obj ? getPath(obj) : NULL;
        NSString *path = SGNormalizePath(raw ? [NSString stringWithUTF8String:raw] : nil);
        freeQuery(q);
        if (SGIsDataContainerPath(path)) found = path;
    }
    dlclose(mgr);
    return found;
}

NSString *_Nullable SGContainerPathForBundleID(NSString *bundleID, NSString *_Nullable *_Nullable diagnostic) {
    if (diagnostic) *diagnostic = nil;
    if (!SGIsWellFormedBundleID(bundleID)) {
        if (diagnostic) *diagnostic = [NSString stringWithFormat:@"container-not-found: malformed bundle ID (%@)",
                                       bundleID ?: @"(nil)"];
        return nil;
    }

    NSMutableDictionary<NSString *, NSString *> *cache = SGContainerCache();
    @synchronized (cache) {
        NSString *cached = cache[bundleID];
        if (cached.length) {
            struct stat st;
            // 容器根 lstat 被沙盒拦（EPERM）不等于已删除，只认 ENOENT 为失效。
            if (!(lstat(cached.fileSystemRepresentation, &st) != 0 && errno == ENOENT)) {
                return cached;
            }
            [cache removeObjectForKey:bundleID];
        }
    }

    NSString *grantDiagnostic = nil;
    NSString *path = SGContainerFromDirectScan(bundleID, &grantDiagnostic);
    if (!path) path = SGContainerFromProxy(bundleID);
    if (!path) path = SGContainerFromQuery(bundleID);
    if (!path) {
        for (WCLSApp *app in WCLaunchServicesApps()) {
            if ([app.bundleID isEqualToString:bundleID]) {
                path = SGNormalizePath(app.container);
                break;
            }
        }
    }

    if (path.length && SGIsDataContainerPath(path)) {
        // metadata 读得到且登记的不是这个 Bundle ID：定位到了别人的
        // 容器（旧容器残留/数据库过期），宁可报找不到也不能写错地方。
        NSString *owner = SGContainerMetadataIdentifier(path);
        if (!owner || [owner isEqualToString:bundleID]) {
            @synchronized (cache) { cache[bundleID] = path; }
            return path;
        }
        if (diagnostic) {
            *diagnostic = [NSString stringWithFormat:
                           @"container-not-found: located container belongs to another app (%@)", owner];
        }
        return nil;
    }
    if (diagnostic) {
        // grant 失败的分类关键词优先（carrier / hotd0g-unavailable），
        // 否则就是单纯没找到这个应用的容器。
        *diagnostic = grantDiagnostic.length
            ? grantDiagnostic
            : [NSString stringWithFormat:@"container-not-found: no container for %@", bundleID];
    }
    return nil;
}
