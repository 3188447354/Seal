// SPDX-License-Identifier: GPL-3.0-only
//
//  SealGlassCore.m
//  Seal 液态玻璃核心层门面：微信开关逻辑整合自 GlassForSlabs
//  （VincentGan260/GlassForSlabs，GPL-3.0）的 ZBWeChatStore，
//  底层引擎 / 通道移植自 WCLab（huami1314/WCLab，GPL-3.0-only）
//  与 hotd0g（lostfnm/hotd0g，GPL-3.0-or-later）；QQ 见 SealGlassQQStore。
//
//  Seal 适配：以容器路径为参数（多开微信各操作各的）；微信 / QQ 运行中
//  拒绝写入（target-running）；快照保存失败中止写入；写后回读校验；
//  失败 diagnostic 按 carrier > application-identifier >
//  hotd0g-unavailable 的优先级归一成单一可分类关键词。
//

#import "SealGlassCore.h"
#import "SealGlassInternal.h"
#import "SealGlassQQStore.h"
#import "WCSandbox.h"
#import "WCHotd0g.h"
#import "WCLabExptEngine.h"

#import <CommonCrypto/CommonDigest.h>
#import <sys/stat.h>
#include <stdlib.h>

static NSString *const kWeChatGlassKey = @"clicfg_ios26_redesign_enabled";

@implementation SealGlassResult
@end

/// 全部公开操作串行化：grant 静态状态、备份文件、容器缓存都不并发。
static NSLock *SGCoreLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

/// 失败分类归一成单一关键词：Swift 侧按子串优先级分类，复合诊断里
/// 混着多个关键词会被宽泛词抢走，所以选定主关键词后把其余关键词
/// 从文本里抹掉。优先级：运行中 / 缓存缺失（具体）> 载体缺失 >
/// 签名形态 > 通道不可用。
static NSString *SGClassifyDiagnostic(NSString *diagnostic) {
    if (!diagnostic.length) return @"hotd0g-unavailable: unknown failure";
    NSString *primary = nil;
    NSString *text = diagnostic;
    // 只按第一行选主关键词：首行是分类词，后面是诊断日志正文，
    // 正文里偶然出现的词（如日志里提到的 carrier）不能抢分类。
    NSString *firstLine = [text componentsSeparatedByString:@"\n"].firstObject ?: text;
    if ([firstLine containsString:@"target-running"]) {
        primary = @"target-running";
    } else if ([firstLine containsString:@"mmexpt-not-found"]) {
        primary = @"mmexpt-not-found";
    } else if ([firstLine containsString:@"qq-account-not-found"]) {
        primary = @"qq-account-not-found";
    } else if ([firstLine containsString:@"container-not-found"]) {
        primary = @"container-not-found";
    } else if ([firstLine containsString:@"carrier"]) {
        primary = @"carrier";
    } else if ([firstLine containsString:@"hotd0g-backoff"]) {
        primary = @"hotd0g-backoff";
    } else {
        NSString *signature = SGSignatureDiagnostic();
        if (signature) {
            primary = @"application-identifier";
            text = [NSString stringWithFormat:@"%@; %@", signature, text];
        } else if ([firstLine containsString:@"hotd0g-unavailable"]) {
            primary = @"hotd0g-unavailable";
        }
    }
    if (!primary) return text;
    NSDictionary<NSString *, NSString *> *neutral = @{
        @"target-running": @"target busy",
        @"hotd0g-backoff": @"channel cooling down",
        @"hotd0g-unavailable": @"channel unavailable",
        @"application-identifier": @"signing identifier",
        @"mmexpt-not-found": @"experiment cache missing",
        @"qq-account-not-found": @"account config missing",
        @"carrier": @"provider bookmark",
        @"container-not-found": @"container missing",
    };
    for (NSString *keyword in neutral) {
        if ([keyword isEqualToString:primary]) continue;
        text = [text stringByReplacingOccurrencesOfString:keyword
                                               withString:neutral[keyword]];
    }
    return text;
}

static SealGlassResult *SGClassified(SealGlassResult *result) {
    if (!result.ok) result.diagnostic = SGClassifyDiagnostic(result.diagnostic);
    return result;
}

#pragma mark - 微信辅助

/// 只认数据容器根路径：/private/var/mobile/Containers/Data/Application/<UUID>。
static NSString *_Nullable SGNormalizedWeChatContainer(NSString *containerPath) {
    if (![containerPath isKindOfClass:NSString.class] || !containerPath.length) return nil;
    NSString *path = containerPath;
    if ([path hasPrefix:@"/var/"]) path = [@"/private" stringByAppendingString:path];
    while (path.length > 1 && [path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
    NSString *root = @"/private/var/mobile/Containers/Data/Application/";
    if (![path hasPrefix:root]) return nil;
    NSString *uuid = [path substringFromIndex:root.length];
    if (![[NSUUID alloc] initWithUUIDString:uuid]) return nil;
    return path;
}

static NSString *SGTagForDir(NSString *dir) {
    NSData *data = [dir dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH] = {0};
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:12];
    for (int i = 0; i < 6; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static BOOL SGWeChatValueIsOn(NSString *_Nullable value) {
    if (!value.length) return NO;
    return ![value isEqualToString:@"0"] &&
           ![value.lowercaseString isEqualToString:@"false"];
}

/// 保存某 mmexpt 目录的原始状态快照（首次开启前）。成功返回 YES。
static BOOL SGSaveWeChatSnapshot(NSString *dir, NSString *container,
                                 NSString *statePath, NSMutableString *log) {
    WCLabKeyState *state = [WCLabExptEngine stateForKey:kWeChatGlassKey inDirectory:dir];
    if (!state.readable) {
        [log appendFormat:@"snapshot aborted, cache unreadable: %@\n", state.log ?: @"?"];
        return NO;
    }
    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
    entry[@"exists"] = @(state.exists);
    if (state.exptId.length) entry[@"exptId"] = state.exptId;
    if (state.itemBytes.length) entry[@"itemBytes"] = state.itemBytes;
    if (state.value.length) entry[@"value"] = state.value;
    NSDictionary *snapshot = @{kWeChatGlassKey: entry, @"dir": dir, @"container": container};
    NSData *plist = [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0 error:nil];
    if (!plist.length || !SGWriteData(statePath, plist)) {
        [log appendFormat:@"snapshot save failed: %@\n", statePath];
        return NO;
    }
    [log appendFormat:@"original state snapshot saved (was %@)\n",
     state.exists ? (state.value ?: @"(nil)") : @"absent"];
    return YES;
}

/// 快照文件存在且能解析出本键的条目。文件在但解析不了（写一半被杀等）
/// 视为无效：开启时若当前是关的就重新快照，关闭时走无快照还原并清掉它，
/// 不能让一份坏快照永久挡住之后每一次开关。
static BOOL SGWeChatSnapshotIsUsable(NSString *statePath) {
    NSData *sd = SGReadData(statePath);
    if (!sd.length) return NO;
    NSDictionary *snapshot = [NSPropertyListSerialization propertyListWithData:sd
                                                                       options:0 format:NULL error:nil];
    return [snapshot isKindOfClass:NSDictionary.class] &&
           [snapshot[kWeChatGlassKey] isKindOfClass:NSDictionary.class];
}

/// 解锁并还原到快照状态；没有快照时把我们写入的键移除 / 写 0。
/// 成功返回 YES 且缓存保持解锁（让微信恢复正常同步）。
static BOOL SGRestoreWeChatDir(NSString *dir, NSString *container,
                               NSString *statePath, NSMutableString *log) {
    WCSetCacheFilesLocked(dir, NO);
    NSData *sd = SGReadData(statePath);
    NSDictionary *snapshot = sd.length
        ? [NSPropertyListSerialization propertyListWithData:sd options:0 format:NULL error:nil]
        : nil;
    NSDictionary *entry = [snapshot isKindOfClass:NSDictionary.class] ? snapshot[kWeChatGlassKey] : nil;
    if ([entry isKindOfClass:NSDictionary.class] &&
        snapshot[@"container"] && ![snapshot[@"container"] isEqual:container]) {
        [log appendString:@"snapshot belongs to another container, ignoring it\n"];
        entry = nil;
    }

    BOOL ok = NO;
    if ([entry isKindOfClass:NSDictionary.class]) {
        BOOL existed = [entry[@"exists"] boolValue];
        NSString *exptId = [entry[@"exptId"] isKindOfClass:NSString.class] ? entry[@"exptId"] : nil;
        NSData *itemBytes = [entry[@"itemBytes"] isKindOfClass:NSData.class] ? entry[@"itemBytes"] : nil;
        if (itemBytes.length == 0) itemBytes = nil;
        WCLabWriteResult *result;
        if (existed && itemBytes.length && exptId.length) {
            result = [WCLabExptEngine restoreKey:kWeChatGlassKey exptId:exptId
                                       itemBytes:itemBytes inDirectory:dir];
        } else if (!existed) {
            result = [WCLabExptEngine restoreKey:kWeChatGlassKey exptId:nil
                                       itemBytes:nil inDirectory:dir];
        } else {
            result = [WCLabExptEngine writeKey:kWeChatGlassKey value:@"0" inDirectory:dir];
        }
        if (result.log.length) [log appendString:result.log];
        ok = result.ok;
        if (ok) {
            // 回读校验：原本不存在则键应消失；原本存在则值应回到原值。
            WCLabKeyState *after = [WCLabExptEngine stateForKey:kWeChatGlassKey inDirectory:dir];
            NSString *wantValue = [entry[@"value"] isKindOfClass:NSString.class] ? entry[@"value"] : nil;
            ok = after.readable &&
                 (existed ? (wantValue ? [after.value isEqualToString:wantValue]
                                       : after.exists)
                          : !after.exists);
            if (!ok) [log appendString:@"restore read-back verification failed\n"];
        }
        if (ok) [NSFileManager.defaultManager removeItemAtPath:statePath error:nil];
    } else {
        WCLabKeyState *current = [WCLabExptEngine stateForKey:kWeChatGlassKey inDirectory:dir];
        if (!current.readable) {
            [log appendFormat:@"cache unreadable: %@\n", current.log ?: @"?"];
            return NO;
        }
        if (!current.exists) {
            ok = YES;
        } else {
            unsigned long long eid = strtoull(current.exptId.UTF8String ?: "", NULL, 10);
            WCLabWriteResult *result;
            if (eid >= (unsigned long long)WCLabSyntheticExptIdBase) {
                result = [WCLabExptEngine restoreKey:kWeChatGlassKey exptId:nil
                                           itemBytes:nil inDirectory:dir];
            } else {
                result = [WCLabExptEngine writeKey:kWeChatGlassKey value:@"0" inDirectory:dir];
            }
            if (result.log.length) [log appendString:result.log];
            ok = result.ok;
        }
        // 无快照还原成功后清掉坏快照文件，下次开启重新建立原始快照。
        if (ok) [NSFileManager.defaultManager removeItemAtPath:statePath error:nil];
    }
    if (ok) {
        WCSetCacheFilesLocked(dir, NO);
    } else {
        // 还原失败且键还开着：重新锁定保住现状，等用户重试关闭；
        // 不锁的话微信一启动同步就可能把实验表写回，状态无声漂移。
        WCLabKeyState *current = [WCLabExptEngine stateForKey:kWeChatGlassKey inDirectory:dir];
        if (current.readable && current.exists && SGWeChatValueIsOn(current.value)) {
            WCSetCacheFilesLocked(dir, YES);
            [log appendString:@"restore failed, cache re-locked to preserve state for retry\n"];
        }
    }
    return ok;
}

/// 打开微信容器并定位 mmexpt 目录。成功返回目录数组并置 *outToken；
/// 失败返回 nil 并置 *outResult。调用方负责释放 token。
static NSArray<NSString *> *_Nullable SGOpenWeChatDirs(NSString *containerPath,
                                                       NSString *_Nullable *_Nullable outContainer,
                                                       int64_t *outToken,
                                                       SealGlassResult *_Nullable *_Nullable outResult) {
    *outToken = -1;
    NSString *container = SGNormalizedWeChatContainer(containerPath);
    if (!container) {
        if (outResult) *outResult = SGMakeResult(NO, @"找不到微信数据目录，请确认已安装并至少打开过一次微信",
            [NSString stringWithFormat:@"container-not-found: invalid container path (%@)",
             containerPath ?: @"(nil)"], nil);
        return nil;
    }
    if (outContainer) *outContainer = container;
    NSString *method = nil;
    int64_t token = WCGrantAccess(container, &method);
    if (token < 0) {
        // 容器 UUID 已变时旧路径永远打不开：清掉指向它的定位缓存，
        // 调用方重新定位后能拿到新容器，不被旧路径永久挡住。
        SGInvalidateContainerCacheForPath(container);
        if (outResult) *outResult = SGMakeResult(NO, @"无法访问微信数据目录",
                                                 method ?: @"hotd0g-unavailable: grant failed", nil);
        return nil;
    }
    NSString *diag = nil;
    NSArray<NSString *> *dirs = WCExptDirectoriesInContainer(container, &diag);
    if (!dirs.count) {
        WCReleaseAccess(token);
        NSString *diagnostic = diag.length ? diag : @"no mmexpt directory";
        if (![diagnostic containsString:@"carrier"] &&
            ![diagnostic containsString:@"hotd0g-unavailable"]) {
            diagnostic = [NSString stringWithFormat:@"mmexpt-not-found: %@", diagnostic];
        }
        if (outResult) *outResult = SGMakeResult(NO, @"未找到微信实验缓存（请确认已安装微信并登录过）",
                                                 diagnostic, nil);
        return nil;
    }
    *outToken = token;
    return dirs;
}

#pragma mark - SealGlassCore

@implementation SealGlassCore

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)weChatApps {
    [SGCoreLock() lock];
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *apps = [NSMutableArray array];
    for (WCWeChatApp *app in WCWeChatApps()) {
        [apps addObject:@{@"bundleID": app.bundleID ?: @"",
                          @"displayName": app.displayName ?: app.bundleID ?: @"",
                          @"containerPath": app.containerPath ?: @""}];
    }
    [SGCoreLock() unlock];
    return apps;
}

+ (nullable NSString *)containerPathForBundleID:(NSString *)bundleID
                            diagnostic:(NSString *_Nullable *_Nullable)diagnostic {
    [SGCoreLock() lock];
    NSString *diag = nil;
    NSString *path = SGContainerPathForBundleID(bundleID, &diag);
    if (!path && diagnostic) *diagnostic = SGClassifyDiagnostic(diag);
    [SGCoreLock() unlock];
    return path;
}

+ (BOOL)isProcessRunning:(NSString *)processName {
    return WCProcessIsRunning(processName);
}

+ (nullable NSString *)appVersionForBundleID:(NSString *)bundleID {
    return SGAppVersionForBundleID(bundleID);
}

+ (SealGlassResult *)inspectWeChatContainer:(NSString *)containerPath {
    [SGCoreLock() lock];
    NSString *container = nil;
    int64_t token = -1;
    SealGlassResult *failure = nil;
    NSArray<NSString *> *dirs = SGOpenWeChatDirs(containerPath, &container, &token, &failure);
    if (!dirs) {
        [SGCoreLock() unlock];
        return SGClassified(failure);
    }
    NSMutableString *log = [NSMutableString string];
    [log appendFormat:@"WeChat container: %@\n", container];
    NSUInteger readable = 0;
    BOOL anyOn = NO;
    for (NSString *dir in dirs) {
        WCLabKeyState *state = [WCLabExptEngine stateForKey:kWeChatGlassKey inDirectory:dir];
        BOOL locked = WCCacheFilesLocked(dir);
        if (state.readable) {
            readable++;
            BOOL on = state.exists && SGWeChatValueIsOn(state.value);
            if (on) anyOn = YES;
            [log appendFormat:@"mmexpt %@: %@ (value=%@, exptId=%@, locked=%@)\n",
             dir.lastPathComponent, on ? @"on" : @"off",
             state.value.length ? state.value : @"absent",
             state.exptId.length ? state.exptId : @"-", locked ? @"yes" : @"no"];
        } else {
            [log appendFormat:@"mmexpt %@: unreadable (%@)\n",
             dir.lastPathComponent, state.log ?: @"?"];
        }
    }
    WCReleaseAccess(token);
    [SGCoreLock() unlock];
    if (!readable) {
        return SGClassified(SGMakeResult(NO, @"微信实验缓存不可读（请确认已登录微信）",
            [NSString stringWithFormat:@"mmexpt-not-found: cache unreadable\n%@", log], nil));
    }
    return SGMakeResult(YES, anyOn ? @"微信液态玻璃已开启" : @"微信液态玻璃未开启",
                        [NSString stringWithFormat:@"ok\n%@", log], @(anyOn));
}

+ (SealGlassResult *)setWeChatGlassEnabled:(BOOL)enabled containerPath:(NSString *)containerPath {
    WCHotd0gClearBackoff();
    [SGCoreLock() lock];
    if (WCProcessIsRunning(@"WeChat")) {
        [SGCoreLock() unlock];
        return SGMakeResult(NO, @"微信正在运行，请先完全退出微信后重试",
                            @"target-running: WeChat", nil);
    }
    NSString *container = nil;
    int64_t token = -1;
    SealGlassResult *failure = nil;
    NSArray<NSString *> *dirs = SGOpenWeChatDirs(containerPath, &container, &token, &failure);
    if (!dirs) {
        [SGCoreLock() unlock];
        return SGClassified(failure);
    }

    NSMutableString *log = [NSMutableString string];
    [log appendFormat:@"WeChat container: %@\n", container];
    NSString *backupRoot = [SGBackupRoot() stringByAppendingPathComponent:@"WeChat"];
    NSUInteger okCount = 0, failCount = 0;
    for (NSString *dir in dirs) {
        NSString *tag = SGTagForDir(dir);
        NSString *bdir = [backupRoot stringByAppendingPathComponent:tag];
        [[NSFileManager defaultManager] createDirectoryAtPath:bdir
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *statePath = [bdir stringByAppendingPathComponent:@"state.plist"];
        if (enabled) {
            // 快照只备一次、永不覆盖原始状态；但坏快照（解析不了）不算数：
            // 当前是关的时候重新快照，当前已开则保留（关的时候走无快照
            // 还原），绝不把「我们写开的状态」快照成原始状态。
            BOOL snapshotUsable = SGWeChatSnapshotIsUsable(statePath);
            if (!snapshotUsable) {
                WCLabKeyState *current = [WCLabExptEngine stateForKey:kWeChatGlassKey inDirectory:dir];
                BOOL currentlyOn = current.readable && current.exists &&
                                   SGWeChatValueIsOn(current.value);
                if (!currentlyOn &&
                    !SGSaveWeChatSnapshot(dir, container, statePath, log)) {
                    failCount++;
                    continue;
                }
                if (currentlyOn && SGFileExists(statePath)) {
                    [log appendString:@"snapshot unreadable while already on, keeping it for no-snapshot restore\n"];
                }
            }
            BOOL wasLocked = WCCacheFilesLocked(dir);
            WCSetCacheFilesLocked(dir, NO);
            WCLabWriteResult *result = [WCLabExptEngine writeKey:kWeChatGlassKey
                                                           value:@"1" inDirectory:dir];
            if (result.log.length) [log appendString:result.log];
            if (result.ok) {
                WCLabKeyState *after = [WCLabExptEngine stateForKey:kWeChatGlassKey inDirectory:dir];
                BOOL verified = after.readable && after.exists && SGWeChatValueIsOn(after.value);
                // 写入后锁定，避免微信启动/同步时把实验表写回覆盖。
                BOOL locked = WCSetCacheFilesLocked(dir, YES) && WCCacheFilesLocked(dir);
                if (verified && locked) {
                    okCount++;
                    [log appendFormat:@"enabled and locked %@\n", tag];
                } else {
                    failCount++;
                    [log appendFormat:@"enabled but %@ %@\n", tag,
                     verified ? @"cache lock failed" : @"read-back verification failed"];
                }
            } else {
                failCount++;
                if (wasLocked) WCSetCacheFilesLocked(dir, YES);
                [log appendFormat:@"write failed %@\n", tag];
            }
        } else {
            if (SGRestoreWeChatDir(dir, container, statePath, log)) {
                okCount++;
                [log appendFormat:@"disabled, restored and unlocked %@\n", tag];
            } else {
                failCount++;
                [log appendFormat:@"disable failed %@\n", tag];
            }
        }
    }
    WCReleaseAccess(token);
    [SGCoreLock() unlock];

    if (failCount) {
        return SGClassified(SGMakeResult(NO, @"微信配置写入失败，详情见诊断",
            [NSString stringWithFormat:@"wechat-write-failed: ok=%lu failed=%lu\n%@",
             (unsigned long)okCount, (unsigned long)failCount, log], nil));
    }
    return SGMakeResult(YES,
                        enabled ? @"微信液态玻璃已写入，请重新打开微信"
                                : @"微信液态玻璃已关闭并还原，请重新打开微信",
                        [NSString stringWithFormat:@"ok\n%@", log], @(enabled));
}

+ (SealGlassResult *)inspectQQBundleID:(NSString *)bundleID {
    [SGCoreLock() lock];
    SealGlassResult *result = [SealGlassQQStore inspectBundleID:bundleID];
    [SGCoreLock() unlock];
    return SGClassified(result);
}

+ (SealGlassResult *)setQQGlassEnabled:(BOOL)enabled bundleID:(NSString *)bundleID {
    WCHotd0gClearBackoff();
    [SGCoreLock() lock];
    if (WCProcessIsRunning(@"QQ")) {
        [SGCoreLock() unlock];
        return SGMakeResult(NO, @"QQ 正在运行，请先完全退出 QQ 后重试",
                            @"target-running: QQ", nil);
    }
    SealGlassResult *result = [SealGlassQQStore setEnabled:enabled bundleID:bundleID];
    [SGCoreLock() unlock];
    return SGClassified(result);
}

+ (NSString *)diagnostics {
    [SGCoreLock() lock];
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"bundle ID: %@\n", NSBundle.mainBundle.bundleIdentifier ?: @"?"];
    // 诊断会进主日志：签名标识只报形态，不写完整 Team ID。
    NSString *appID = SGApplicationIdentifier();
    [out appendFormat:@"application-identifier: %@\n",
     !appID.length ? @"(missing)"
                   : ([appID containsString:@"*"] ? @"(wildcard)" : @"(present)")];
    NSString *signature = SGSignatureDiagnostic();
    [out appendFormat:@"signature form: %@\n", signature ? @"unsupported" : @"ok"];
    [out appendString:@"hotd0g:\n"];
    [out appendString:WCHotd0gDiagnostics()];
    [out appendFormat:@"WeChat running: %@\n", WCProcessIsRunning(@"WeChat") ? @"yes" : @"no"];
    [out appendFormat:@"QQ running: %@\n", WCProcessIsRunning(@"QQ") ? @"yes" : @"no"];
    [out appendFormat:@"backup root: %@\n", SGBackupRoot()];
    [SGCoreLock() unlock];
    return out;
}

@end
