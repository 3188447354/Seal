// SPDX-License-Identifier: GPL-3.0
//
//  SealGlassQQStore.m
//  QQ 液态玻璃（基于 QQ 9.3.95 的逆向结论）。
//  移植自 GlassForSlabs（VincentGan260/GlassForSlabs，GPL-3.0）
//  Sources/ObjC/ZBQQStore.m。
//
//  新机制（9.3.95）：
//    Library/Preferences/<bundleID>.plist
//    键：qq_liquid_glass_enabled_<uin>（NSUserDefaults 布尔值）
//    读取路径：-[QQTabBarController isLiquidGlassEnabled] / setLiquidGlassEnabled:
//    生效条件：iOS >= 27、非 SE 机型、当前账号 uin 非空、支持的主题。
//
//  旧机制（9.3.90 / 玻璃助手 1.5.6，仅作兼容保留）：
//    Documents/mmkv/<uin>_mmkv.UnitedConfig.storage + .crc
//    键：qq_liquid_glass_enabled_key_switch（1 字节 0/1）
//
//  本工具以偏好键为主开关，同时把旧版 MMKV 键双写（存在对应存储文件时）；
//  首次修改前按账号备份原始状态（只备不覆盖）；开启写开、关闭写显式关，
//  不靠删除偏好键关——删键后账号发现只剩旧版 MMKV 一条路，9.3.95 无
//  MMKV 存储时账号从此找不到、之后每次开关都失败。账号发现三源合并：
//  偏好键、旧版 MMKV 存储、Seal 备份目录里的已知账号。
//
//  Seal 适配：Bundle ID 参数化（多开 mapped ID 的容器与偏好文件都按它找，
//  不写死 com.tencent.mqq）；备份按 Bundle ID 分目录；grant 统一走 hotd0g
//  并在整个操作期间持有、结束释放；备份失败中止该账号；偏好写失败回滚 MMKV。
//  注意：MMKV CRC 用 zlib crc32，需链接 libz（见交付报告）。
//

#import "SealGlassQQStore.h"
#import "SealGlassInternal.h"
#import "WCSandbox.h"
#import <zlib.h>
#import <sys/stat.h>

static NSString *const kQQKeySwitch = @"qq_liquid_glass_enabled_key_switch";
static NSString *const kQQKeyPrefix = @"qq_liquid_glass_enabled_";

#pragma mark - MMKV v5-7 (QQ UnitedConfig，旧版兼容)

static void QQPuts(NSMutableData *d, uint64_t v) {
    do {
        uint8_t b = (uint8_t)(v & 0x7f);
        v >>= 7;
        if (v) b |= 0x80;
        [d appendBytes:&b length:1];
    } while (v);
}

static BOOL QQVarint(const uint8_t *p, NSUInteger len, NSUInteger *off, uint64_t *out) {
    uint64_t v = 0; int shift = 0;
    while (*off < len && shift <= 63) {
        uint8_t b = p[(*off)++];
        if (shift == 63 && (b & 1)) return NO;
        v |= (uint64_t)(b & 0x7f) << shift;
        if (!(b & 0x80)) { *out = v; return YES; }
        shift += 7;
    }
    return NO;
}

/// 解析 QQ MMKV 存储。返回 YES 时 entries 为 key -> NSData 值。
static BOOL QQKVDecode(NSData *data, NSData *meta, NSMutableDictionary<NSString *, NSData *> *_Nullable *_Nullable entries, NSString *_Nullable *_Nullable errText) {
    NSString *err = nil;
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    if (data.length < 8 || data.length > 0x4000000) err = @"配置文件大小或元数据结构不支持";
    if (!err && (meta.length < 0x70 || meta.length > 0x10000)) err = @"配置文件大小或元数据结构不支持";
    const uint8_t *m = meta.bytes;
    const uint8_t *d = data.bytes;
    uint32_t ver = 0, eff = 0, crc = 0;
    if (!err) {
        memcpy(&ver, m + 4, 4); memcpy(&eff, m + 0x1c, 4); memcpy(&crc, m, 4);
        if (!((ver >= 5 && ver <= 7) || ver == 4)) err = @"配置文件版本或有效长度不支持";
    }
    if (!err) {
        if (eff == 0 || data.length - 4 < eff) err = @"配置文件版本或有效长度不支持";
    }
    if (!err) {
        for (int i = 0x0c; i < 0x1c; i++) if (m[i] != 0) { err = @"当前配置使用加密格式，未进行修改"; break; }
    }
    if (!err && ver >= 5 && (m[0x68] & 1)) err = @"当前配置启用了键过期格式，未进行修改";
    if (!err) {
        uint32_t c = (uint32_t)crc32(0L, d + 4, eff);
        if (c != crc) err = @"配置与 CRC 文件不匹配，请完全退出 QQ 后重试";
    }
    if (!err) {
        const uint8_t *p = d + 4; NSUInteger len = eff; NSUInteger off = 0; uint64_t tmp = 0;
        if (!QQVarint(p, len, &off, &tmp)) err = @"无法解析配置容器头";
        // QQ 的 MMKV v4 负载从头部 varint 之后一直排到有效长度末尾（没有额外的 tail）。
        while (!err && off < len) {
            uint64_t klen = 0, vlen = 0;
            if (!QQVarint(p, len, &off, &klen) || klen == 0 || klen > 0x1000 || off + klen > len) { err = @"配置键长度越界"; break; }
            NSString *key = [[NSString alloc] initWithBytes:p + off length:(NSUInteger)klen encoding:NSUTF8StringEncoding];
            off += (NSUInteger)klen;
            if (!key.length) { err = @"配置键长度越界"; break; }
            if (!QQVarint(p, len, &off, &vlen) || vlen > 0xffffff || off + vlen > len) { err = @"配置值结构无法完整解析"; break; }
            if (vlen > 0) dict[key] = [NSData dataWithBytes:p + off length:(NSUInteger)vlen];
            else [dict removeObjectForKey:key];
            off += (NSUInteger)vlen;
        }
        if (!err && off != len) err = @"配置值结构无法完整解析";
    }
    if (err) { if (errText) *errText = err; return NO; }
    if (entries) *entries = dict;
    return YES;
}

/// 按 QQ 的 MMKV v4 布局追加/覆盖一个键值（与玻璃助手一致：在有效负载末尾追加，
/// 增长文件按 16 KB 对齐，更新 data[0] 与 meta[0] / meta[0x1c]）。
/// value 为 nil 表示删除该键（追加一条 vlen=0 记录）。
static BOOL QQKVSetEntry(NSData *oldData, NSData *oldMeta, NSString *key, NSData *_Nullable value,
                         NSData *_Nullable *_Nullable outData, NSData *_Nullable *_Nullable outMeta,
                         BOOL *_Nullable outChanged, NSString *_Nullable *_Nullable errText) {
    NSMutableDictionary *entries = nil;
    NSString *err = nil;
    if (!QQKVDecode(oldData, oldMeta, &entries, &err)) { if (errText) *errText = err; return NO; }
    NSData *existing = entries[key];
    if ((existing == nil && value == nil) || (existing && value && [existing isEqualToData:value])) {
        if (outData) *outData = oldData;
        if (outMeta) *outMeta = oldMeta;
        if (outChanged) *outChanged = NO;
        return YES;
    }
    const uint8_t *od = oldData.bytes, *om = oldMeta.bytes;
    uint32_t prefix = 0, metaSize = 0;
    memcpy(&prefix, od, 4);
    memcpy(&metaSize, om + 0x1c, 4);
    if (prefix != metaSize || metaSize > oldData.length - 4) {
        if (errText) *errText = @"QQ MMKV 长度字段不一致，未进行修改";
        return NO;
    }
    NSData *kb = [key dataUsingEncoding:NSUTF8StringEncoding];
    if (!kb.length || kb.length > 0x1000) { if (errText) *errText = @"无效的配置键"; return NO; }
    NSMutableData *entry = [NSMutableData data];
    QQPuts(entry, kb.length);
    [entry appendData:kb];
    QQPuts(entry, value.length);
    if (value.length) [entry appendData:value];

    uint64_t newSize64 = (uint64_t)metaSize + entry.length;
    if (newSize64 > 0x3FFFFFD) { if (errText) *errText = @"配置文件增长超过限制"; return NO; }
    uint32_t newSize = (uint32_t)newSize64;
    NSMutableData *newData = [oldData mutableCopy];
    NSUInteger needed = (NSUInteger)newSize + 4;
    if (newData.length < needed) {
        NSUInteger grown = (needed + 0x4003) & ~(NSUInteger)0x3fff;
        [newData setLength:grown];
    }
    [newData replaceBytesInRange:NSMakeRange((NSUInteger)metaSize + 4, entry.length)
                        withBytes:entry.bytes length:entry.length];
    memcpy((uint8_t *)newData.mutableBytes, &newSize, 4);
    uint32_t crc = (uint32_t)crc32(0L, (const Bytef *)newData.bytes + 4, (uInt)newSize);
    NSMutableData *newMeta = [oldMeta mutableCopy];
    uint8_t *nm = newMeta.mutableBytes;
    memcpy(nm, &crc, 4);
    memcpy(nm + 0x1c, &newSize, 4);

    NSMutableDictionary *check = nil;
    NSString *verr = nil;
    if (!QQKVDecode(newData, newMeta, &check, &verr)) {
        if (errText) *errText = [@"写入前回读比较失败：" stringByAppendingString:verr ?: @"?"];
        return NO;
    }
    NSData *got = check[key];
    if (value.length ? ![value isEqualToData:got] : (got != nil)) {
        if (errText) *errText = @"写入前回读比较失败，未修改文件";
        return NO;
    }
    if (outData) *outData = newData;
    if (outMeta) *outMeta = newMeta;
    if (outChanged) *outChanged = YES;
    return YES;
}

#pragma mark - QQ container helpers

static NSString *QQPrefsPath(NSString *container, NSString *bundleID) {
    return [container stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Library/Preferences/%@.plist", bundleID]];
}

static BOOL QQValidAccountName(NSString *s) {
    if (s.length < 5 || s.length > 15) return NO;
    return [s rangeOfCharacterFromSet:[NSCharacterSet decimalDigitCharacterSet].invertedSet].location == NSNotFound;
}

/// 偏好里已有 qq_liquid_glass_enabled_<uin> 的账号。
static NSArray<NSString *> *QQPrefAccounts(NSDictionary *prefs) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *k in prefs) {
        if (![k hasPrefix:kQQKeyPrefix]) continue;
        NSString *suf = [k substringFromIndex:kQQKeyPrefix.length];
        if (QQValidAccountName(suf) && ![out containsObject:suf]) [out addObject:suf];
    }
    return out;
}

/// Documents/mmkv 下的 UnitedConfig 存储，按账号索引。调用时须已持有容器扩展。
static NSDictionary<NSString *, NSURL *> *QQStorageMap(NSString *container) {
    NSString *dir = [container stringByAppendingPathComponent:@"Documents/mmkv"];
    NSMutableDictionary<NSString *, NSURL *> *map = [NSMutableDictionary dictionary];
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *n in names) {
        if (![n hasSuffix:@"_mmkv.UnitedConfig.storage"]) continue;
        NSString *acct = [n stringByReplacingOccurrencesOfString:@"_mmkv.UnitedConfig.storage" withString:@""];
        if (!QQValidAccountName(acct) || map[acct]) continue;
        map[acct] = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:n]];
    }
    return map;
}

/// 解析偏好文件。文件不存在/为空返回空字典（可新建）；文件存在但
/// 解析不了返回 nil——调用方必须中止，绝不能拿空字典写回，
/// 那会把 QQ 的全部偏好清掉只剩玻璃键。
static NSMutableDictionary *_Nullable QQLoadMutablePlist(NSData *_Nullable data, NSPropertyListFormat *fmt) {
    *fmt = NSPropertyListBinaryFormat_v1_0;
    if (!data.length) return [NSMutableDictionary dictionary];
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListMutableContainersAndLeaves
                                                        format:fmt error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? [obj mutableCopy] : nil;
}

/// 日志里账号只露首尾各两位（诊断会进主日志，不写完整 QQ 号）。
static NSString *QQMaskedAccount(NSString *uin) {
    if (uin.length <= 4) return @"****";
    return [NSString stringWithFormat:@"%@***%@",
            [uin substringToIndex:2], [uin substringFromIndex:uin.length - 2]];
}

static NSString *QQBackupDirForBundleID(NSString *bundleID) {
    return [[SGBackupRoot() stringByAppendingPathComponent:@"QQ"]
            stringByAppendingPathComponent:bundleID];
}

/// Seal 备份目录里已知的账号。偏好键被删 / 旧版 MMKV 不存在时，
/// 这是账号还能被发现的唯一依据，缺了它开关只能成功一次。
static NSArray<NSString *> *QQBackupAccounts(NSString *bundleID) {
    NSString *dir = QQBackupDirForBundleID(bundleID);
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in [[NSFileManager defaultManager]
                            contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
        if (QQValidAccountName(name) && ![out containsObject:name]) [out addObject:name];
    }
    return out;
}

/// 账号发现三源合并，sources 记录每个账号来自哪几源（诊断用）。
static NSArray<NSString *> *QQDiscoverAccounts(NSDictionary *prefs,
                                              NSDictionary<NSString *, NSURL *> *storageMap,
                                              NSString *bundleID,
                                              NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *sources) {
    NSMutableArray<NSString *> *accounts = [NSMutableArray array];
    void (^add)(NSString *, NSString *) = ^(NSString *uin, NSString *source) {
        if (![accounts containsObject:uin]) [accounts addObject:uin];
        NSMutableArray<NSString *> *list = sources[uin];
        if (!list) { list = [NSMutableArray array]; sources[uin] = list; }
        if (![list containsObject:source]) [list addObject:source];
    };
    for (NSString *uin in QQPrefAccounts(prefs)) add(uin, @"preference");
    for (NSString *uin in storageMap) add(uin, @"mmkv");
    for (NSString *uin in QQBackupAccounts(bundleID)) add(uin, @"backup");
    [accounts sortUsingSelector:@selector(compare:)];
    return accounts;
}

/// grant 之后核对容器归属：metadata 读得到且登记的不是这个 Bundle ID，
/// 说明定位到了别人的/残留的容器，写进去会报成功而真 QQ 没变。
/// 读不到 metadata 不判错（沙盒未放行时常见）。
static BOOL QQContainerBelongsToBundleID(NSString *container, NSString *bundleID) {
    NSString *owner = SGContainerMetadataIdentifier(container);
    return !owner || [owner isEqualToString:bundleID];
}

/// 定位容器 + 申请扩展。成功返回容器路径并置 *outToken（调用方负责释放）；
/// 失败返回 nil 并置 *outResult 为可直接返回的失败结果。
static NSString *_Nullable QQOpenContainer(NSString *bundleID, int64_t *outToken,
                                           SealGlassResult *_Nullable *_Nullable outResult) {
    *outToken = -1;
    if (!SGIsWellFormedBundleID(bundleID)) {
        if (outResult) *outResult = SGMakeResult(NO, @"QQ 标识无效，无法定位 QQ 数据目录",
                                                 @"qq-bundle-id-malformed", nil);
        return nil;
    }
    NSString *diag = nil;
    NSString *container = SGContainerPathForBundleID(bundleID, &diag);
    if (!container.length) {
        // 容器没找到归 container-not-found（007），不要冒充账号缓存缺失（004）：
        // 两者的用户动作完全不同（确认已安装打开过 vs 登录生成缓存）。
        NSString *keyword = diag.length ? diag : @"container-not-found: no container";
        if (![keyword containsString:@"carrier"] &&
            ![keyword containsString:@"hotd0g-unavailable"] &&
            ![keyword containsString:@"hotd0g-backoff"] &&
            ![keyword containsString:@"container-not-found"]) {
            keyword = [NSString stringWithFormat:@"container-not-found: %@", keyword];
        }
        if (outResult) *outResult = SGMakeResult(NO, @"未找到 QQ 数据目录，请确认已安装并启动过 QQ",
                                                 keyword, nil);
        return nil;
    }
    NSString *method = nil;
    int64_t token = WCGrantAccess(container, &method);
    if (token < 0) {
        // 容器 UUID 变化（重装/重签）后缓存指向旧容器，grant 必然打不开；
        // 清缓存重定位一次，路径变了再 grant，不要让旧路径永久挡路
        // （微信每次枚举容器不走这份缓存，所以微信能反复、QQ 不能）。
        NSString *firstMethod = method;
        SGInvalidateContainerCache(bundleID);
        NSString *retryDiag = nil;
        NSString *relocated = SGContainerPathForBundleID(bundleID, &retryDiag);
        if (relocated.length && ![relocated isEqualToString:container]) {
            method = nil;
            token = WCGrantAccess(relocated, &method);
            if (token >= 0 && QQContainerBelongsToBundleID(relocated, bundleID)) {
                *outToken = token;
                return relocated;
            }
            if (token >= 0) {
                WCReleaseAccess(token);
                SGInvalidateContainerCache(bundleID);
                if (outResult) *outResult = SGMakeResult(NO, @"未找到 QQ 数据目录，请确认已安装并启动过 QQ",
                    @"container-not-found: relocated container belongs to another app", nil);
                return nil;
            }
            method = [NSString stringWithFormat:@"%@ (relocated container also failed: %@)",
                      firstMethod ?: @"grant failed", method ?: @"?"];
        } else {
            method = [NSString stringWithFormat:@"%@ (relocation found %@)",
                      firstMethod ?: @"grant failed",
                      relocated.length ? @"the same container" : @"no container"];
        }
        if (outResult) *outResult = SGMakeResult(NO, @"无法访问 QQ 数据目录",
                                                 method ?: @"hotd0g-unavailable: grant failed", nil);
        return nil;
    }
    if (!QQContainerBelongsToBundleID(container, bundleID)) {
        WCReleaseAccess(token);
        SGInvalidateContainerCache(bundleID);
        NSString *retryDiag = nil;
        NSString *relocated = SGContainerPathForBundleID(bundleID, &retryDiag);
        if (relocated.length && ![relocated isEqualToString:container]) {
            NSString *retryMethod = nil;
            int64_t retryToken = WCGrantAccess(relocated, &retryMethod);
            if (retryToken >= 0 && QQContainerBelongsToBundleID(relocated, bundleID)) {
                *outToken = retryToken;
                return relocated;
            }
            if (retryToken >= 0) WCReleaseAccess(retryToken);
        }
        if (outResult) *outResult = SGMakeResult(NO, @"未找到 QQ 数据目录，请确认已安装并启动过 QQ",
            @"container-not-found: located container belongs to another app", nil);
        return nil;
    }
    *outToken = token;
    return container;
}

@implementation SealGlassQQStore

+ (SealGlassResult *)inspectBundleID:(NSString *)bundleID {
    int64_t token = -1;
    SealGlassResult *failure = nil;
    NSString *container = QQOpenContainer(bundleID, &token, &failure);
    if (!container) return failure;

    NSMutableString *log = [NSMutableString string];
    [log appendFormat:@"QQ inspect (%@) container: %@\n", bundleID, container];
    NSString *prefsPath = QQPrefsPath(container, bundleID);
    [log appendFormat:@"preferences file: %@\n", SGFileStateDescription(prefsPath)];
    NSData *pd = SGReadData(prefsPath);
    if (!pd) [log appendFormat:@"preferences read: %@\n", SGLastFileError() ?: @"?"];
    NSDictionary *prefs = pd.length
        ? [NSPropertyListSerialization propertyListWithData:pd options:NSPropertyListImmutable format:NULL error:nil]
        : nil;
    if (![prefs isKindOfClass:NSDictionary.class]) {
        if (pd.length) [log appendString:@"preferences parse failed, treating as empty\n"];
        prefs = @{};
    }
    [log appendFormat:@"preferences keys: %lu\n", (unsigned long)prefs.count];

    NSDictionary<NSString *, NSURL *> *storageMap = QQStorageMap(container);
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *sources =
        [NSMutableDictionary dictionary];
    NSArray<NSString *> *accounts = QQDiscoverAccounts(prefs, storageMap, bundleID, sources);
    [log appendFormat:@"accounts discovered: %lu (preference/mmkv/backup sources merged)\n",
     (unsigned long)accounts.count];

    NSInteger major = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    [log appendFormat:@"system: %@ (QQ 9.3.95 needs iOS 27+, %@)\n",
     NSProcessInfo.processInfo.operatingSystemVersionString,
     major >= 27 ? @"satisfied" : @"not satisfied"];
    if (!storageMap.count)
        [log appendString:@"no legacy MMKV storage (judging by the preference key only)\n"];

    BOOL anyOn = NO;
    for (NSString *uin in accounts) {
        NSString *pk = [kQQKeyPrefix stringByAppendingString:uin];
        id pv = prefs[pk];
        BOOL prefPresent = (pv != nil);
        BOOL prefOn = prefPresent ? [pv boolValue] : NO;

        BOOL mmkvOn = NO;
        NSString *mmkvNote = @"no storage file";
        NSURL *storage = storageMap[uin];
        if (storage) {
            NSData *d = SGReadData(storage.path);
            NSData *m = SGReadData([storage.path stringByAppendingString:@".crc"]);
            NSMutableDictionary *entries = nil;
            NSString *err = nil;
            if (d.length && m.length && QQKVDecode(d, m, &entries, &err)) {
                NSData *v = entries[kQQKeySwitch];
                if (v.length == 1) {
                    mmkvOn = ((const uint8_t *)v.bytes)[0] != 0;
                    mmkvNote = nil;
                } else {
                    mmkvNote = v ? @"unexpected value length" : @"not written";
                }
            } else {
                mmkvNote = err ?: @"file missing";
            }
        }
        // 9.3.95 以偏好键为准；偏好键未设置时回退看旧版 MMKV（兼容旧版 QQ）
        BOOL effective = prefPresent ? prefOn : mmkvOn;
        if (effective) anyOn = YES;
        [log appendFormat:@"account %@ (via %@): preference=%@%@, legacy MMKV=%@%@\n",
         QQMaskedAccount(uin), [sources[uin] componentsJoinedByString:@"+"],
         prefOn ? @"on" : @"off", prefPresent ? @"" : @" (unset)",
         mmkvOn ? @"on" : @"off",
         mmkvNote ? [NSString stringWithFormat:@" (%@)", mmkvNote] : @""];
    }
    WCReleaseAccess(token);

    if (!accounts.count) {
        return SGMakeResult(NO, @"未找到 QQ 账号配置（请先登录并完全退出 QQ 后重试）",
                            [NSString stringWithFormat:@"qq-account-not-found: no account config\n%@", log],
                            nil);
    }
    return SGMakeResult(YES, anyOn ? @"QQ 液态玻璃已开启" : @"QQ 液态玻璃未开启",
                        [NSString stringWithFormat:@"ok\n%@", log], @(anyOn));
}

+ (SealGlassResult *)setEnabled:(BOOL)enabled bundleID:(NSString *)bundleID {
    int64_t token = -1;
    SealGlassResult *failure = nil;
    NSString *container = QQOpenContainer(bundleID, &token, &failure);
    if (!container) return failure;

    NSMutableString *log = [NSMutableString string];
    [log appendFormat:@"QQ setEnabled=%@ (%@) container: %@\n",
     enabled ? @"on" : @"off", bundleID, container];
    NSString *prefsPath = QQPrefsPath(container, bundleID);
    [log appendFormat:@"preferences file: %@\n", SGFileStateDescription(prefsPath)];
    NSData *pd = SGReadData(prefsPath);
    if (!pd) [log appendFormat:@"preferences read: %@\n", SGLastFileError() ?: @"?"];
    NSPropertyListFormat fmt = NSPropertyListBinaryFormat_v1_0;
    NSMutableDictionary *newPrefs = QQLoadMutablePlist(pd, &fmt);
    if (!newPrefs) {
        [log appendString:@"preferences file exists but cannot be parsed, aborting without writing\n"];
        WCReleaseAccess(token);
        return SGMakeResult(NO, @"QQ 偏好文件无法解析，为避免清掉 QQ 的其他设置已中止写入",
                            [NSString stringWithFormat:@"qq-preferences-unreadable: parse failed\n%@", log],
                            nil);
    }
    [log appendFormat:@"preferences keys: %lu, format: %ld\n",
     (unsigned long)newPrefs.count, (long)fmt];
    NSDictionary<NSString *, NSURL *> *storageMap = QQStorageMap(container);
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *sources =
        [NSMutableDictionary dictionary];
    NSArray<NSString *> *accounts = QQDiscoverAccounts(newPrefs, storageMap, bundleID, sources);
    [log appendFormat:@"accounts discovered: %lu (preference/mmkv/backup sources merged)\n",
     (unsigned long)accounts.count];

    if (!accounts.count) {
        WCReleaseAccess(token);
        return SGMakeResult(NO, @"未找到 QQ 账号配置（请先登录并完全退出 QQ 后重试）",
                            [NSString stringWithFormat:@"qq-account-not-found: no account config\n%@", log],
                            nil);
    }

    NSProcessInfo *pi = NSProcessInfo.processInfo;
    if (pi.operatingSystemVersion.majorVersion < 27)
        [log appendFormat:@"note: QQ 9.3.95 needs iOS 27+ for liquid glass (now %@), writing anyway\n",
         pi.operatingSystemVersionString];

    // 备份按 Bundle ID 分目录，多开 QQ 互不覆盖；只备一次、永不覆盖，
    // 容器变化时旧备份仍是原始状态依据（也是账号发现来源）。
    NSString *backup = QQBackupDirForBundleID(bundleID);
    NSMutableArray<NSString *> *prefAffected = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *mmkvRollbacks = [NSMutableArray array];
    NSUInteger prefChanged = 0, mmkvChanged = 0, failed = 0, mmkvWarnings = 0;

    for (NSString *uin in accounts) {
        NSString *masked = QQMaskedAccount(uin);
        NSString *pk = [kQQKeyPrefix stringByAppendingString:uin];
        id oldPref = newPrefs[pk];
        NSURL *storage = storageMap[uin];
        [log appendFormat:@"account %@ (via %@): preference %@ -> %@\n", masked,
         [sources[uin] componentsJoinedByString:@"+"],
         oldPref ? ([oldPref boolValue] ? @"on" : @"off") : @"unset",
         enabled ? @"on" : @"off"];

        NSData *d = nil, *m = nil;
        NSMutableDictionary *entries = nil;
        NSString *decodeErr = nil;
        if (storage) {
            [log appendFormat:@"account %@: legacy MMKV file %@\n", masked,
             SGFileStateDescription(storage.path)];
            d = SGReadData(storage.path);
            m = SGReadData([storage.path stringByAppendingString:@".crc"]);
            if (!d.length || !m.length || !QQKVDecode(d, m, &entries, &decodeErr)) {
                entries = nil;
                if (!decodeErr) decodeErr = SGLastFileError() ?: @"文件缺失";
            }
        }
        NSData *oldMMKV = entries[kQQKeySwitch];
        if (oldMMKV.length != 1) oldMMKV = nil;

        NSString *bdir = [backup stringByAppendingPathComponent:uin];
        NSString *origPath = [bdir stringByAppendingPathComponent:@"OriginalSettings.plist"];
        BOOL backupExists = SGFileExists(origPath);
        if (backupExists) {
            NSData *od = SGReadData(origPath);
            NSDictionary *orig = od.length
                ? [NSPropertyListSerialization propertyListWithData:od options:0 format:NULL error:nil]
                : nil;
            if ([orig isKindOfClass:NSDictionary.class] && orig[@"container"] &&
                ![orig[@"container"] isEqual:container]) {
                [log appendFormat:@"account %@: backup is from another install, keeping it untouched\n",
                 masked];
            }
        }

        // 目标状态定死：开启写开、关闭写显式关。关闭不删偏好键——删键后
        // 账号发现只剩旧版 MMKV，9.3.95 无 MMKV 时之后每次都找不到账号；
        // 也不按备份还原「原本开着」的状态，开关必须能反复拨动。
        NSNumber *targetPref = enabled ? @YES : @NO;
        uint8_t mmkvByte = enabled ? 1 : 0;
        NSData *targetMMKV = [NSData dataWithBytes:&mmkvByte length:1];
        BOOL prefNeedsChange = !(oldPref && [oldPref isEqual:targetPref]);
        // 旧版 MMKV 只要存储可解码就双写目标值（键不存在也创建），
        // 不再只在旧键已存在时才写，避免旧版 QQ 读不到开关。
        BOOL mmkvNeedsChange = (storage && entries) &&
            !(oldMMKV && [oldMMKV isEqualToData:targetMMKV]);

        // 首次修改前建立备份（原始偏好值 + MMKV 原始文件）；快照 plist
        // 写失败中止该账号，MMKV 原文件备份失败只警告（旧版兼容项）。
        if (!backupExists && (prefNeedsChange || mmkvNeedsChange)) {
            NSError *dirError = nil;
            [[NSFileManager defaultManager] createDirectoryAtPath:bdir
                                      withIntermediateDirectories:YES
                                                       attributes:nil error:&dirError];
            if (d.length && m.length) {
                BOOL filesOK = SGWriteData([bdir stringByAppendingPathComponent:@"UnitedConfig.storage.orig"], d) &&
                               SGWriteData([bdir stringByAppendingPathComponent:@"UnitedConfig.storage.orig.crc"], m);
                if (!filesOK) {
                    [log appendFormat:@"account %@: legacy MMKV backup failed (%@), continuing\n",
                     masked, SGLastFileError() ?: @"?"];
                    mmkvWarnings++;
                }
            }
            NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
            snapshot[@"account"] = uin;
            snapshot[@"bundleID"] = bundleID;
            snapshot[@"container"] = container;
            if (oldPref) { snapshot[@"prefPresent"] = @YES; snapshot[@"prefValue"] = oldPref; }
            else snapshot[@"prefPresent"] = @NO;
            if (oldMMKV) { snapshot[@"mmkvPresent"] = @YES; snapshot[@"mmkvValue"] = oldMMKV; }
            else snapshot[@"mmkvPresent"] = @NO;
            NSData *odb = [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                                     format:NSPropertyListBinaryFormat_v1_0
                                                                    options:0 error:nil];
            if (!odb.length || !SGWriteData(origPath, odb)) {
                [log appendFormat:@"account %@: backup snapshot failed (%@%@), account left unchanged\n",
                 masked, SGLastFileError() ?: @"?",
                 dirError ? [NSString stringWithFormat:@"; mkdir: %@", dirError.localizedDescription] : @""];
                failed++;
                continue;
            }
            [log appendFormat:@"account %@: original settings backed up\n", masked];
        }

        // 1) 9.3.95 主开关：偏好键（先改内存字典，全部账号处理完统一落盘）
        if (prefNeedsChange) {
            newPrefs[pk] = targetPref;
            // 键名里嵌着完整账号，日志只记打码账号，不记键名原文。
            [log appendFormat:@"account %@: preference key -> %@\n", masked,
             enabled ? @"on" : @"off"];
            [prefAffected addObject:uin];
            prefChanged++;
        } else {
            [log appendFormat:@"account %@: preference already at target\n", masked];
        }

        // 2) 旧版 MMKV 兼容键双写。主开关是偏好键，MMKV 任何失败只警告
        // 并回滚 MMKV 本身，不把整次操作判失败——否则偏好已写成功却报
        // 失败，用户反复重试永远「失败」。
        if (!storage) {
            [log appendFormat:@"account %@: no legacy MMKV storage, skipping dual-write\n", masked];
        } else if (!entries) {
            [log appendFormat:@"account %@: legacy MMKV unreadable (%@), skipping dual-write\n",
             masked, decodeErr ?: @"unknown"];
            mmkvWarnings++;
        } else if (!mmkvNeedsChange) {
            [log appendFormat:@"account %@: legacy MMKV already at target\n", masked];
        } else {
            NSData *nd = nil, *nm = nil;
            NSString *e2 = nil;
            BOOL did = NO;
            if (!QQKVSetEntry(d, m, kQQKeySwitch, targetMMKV, &nd, &nm, &did, &e2)) {
                [log appendFormat:@"account %@: legacy MMKV encode failed (%@), preference still applies\n",
                 masked, e2 ?: @"?"];
                mmkvWarnings++;
            } else if (did) {
                BOOL wok = SGWritePreserve(storage.path, nd);
                NSString *writeError = wok ? nil : SGLastFileError();
                if (wok) {
                    wok = SGWritePreserve([storage.path stringByAppendingString:@".crc"], nm);
                    if (!wok) writeError = SGLastFileError();
                }
                NSMutableDictionary *chk = nil;
                NSString *e3 = nil;
                if (wok) {
                    NSData *rd = SGReadData(storage.path);
                    NSData *rm = SGReadData([storage.path stringByAppendingString:@".crc"]);
                    NSData *got = nil;
                    if (rd.length && rm.length && QQKVDecode(rd, rm, &chk, &e3)) got = chk[kQQKeySwitch];
                    wok = [targetMMKV isEqualToData:got];
                }
                if (!wok) {
                    [log appendFormat:@"account %@: legacy MMKV write failed (%@), rolled back; preference still applies\n",
                     masked, writeError ?: e3 ?: @"read-back mismatch"];
                    SGWritePreserve(storage.path, d);
                    SGWritePreserve([storage.path stringByAppendingString:@".crc"], m);
                    mmkvWarnings++;
                } else {
                    [log appendFormat:@"account %@: legacy MMKV switch synced and verified\n", masked];
                    [mmkvRollbacks addObject:@{@"path": storage.path, @"data": d, @"meta": m}];
                    mmkvChanged++;
                }
            }
        }
    }

    // 写回 QQ 偏好并回读校验；失败则回滚偏好文件与已写的 MMKV。
    BOOL prefsOK = YES;
    if (prefChanged) {
        // QQ 还没生成过偏好目录时先建目录，否则临时文件落不了地。
        [[NSFileManager defaultManager]
            createDirectoryAtPath:prefsPath.stringByDeletingLastPathComponent
      withIntermediateDirectories:YES attributes:nil error:nil];
        NSData *np = [NSPropertyListSerialization dataWithPropertyList:newPrefs format:fmt options:0 error:nil];
        if (!np.length || !SGWritePreserve(prefsPath, np)) {
            prefsOK = NO;
            [log appendFormat:@"QQ preference write failed: %@ (file %@)\n",
             np.length ? (SGLastFileError() ?: @"?") : @"serialization failed",
             SGFileStateDescription(prefsPath)];
        } else {
            NSDictionary *chk = [NSPropertyListSerialization
                                 propertyListWithData:SGReadData(prefsPath) options:0 format:NULL error:nil];
            NSMutableArray<NSString *> *bad = [NSMutableArray array];
            for (NSString *u in prefAffected) {
                NSString *pk = [kQQKeyPrefix stringByAppendingString:u];
                id want = newPrefs[pk];
                id got = [chk isKindOfClass:NSDictionary.class] ? chk[pk] : nil;
                if (!(got && [got isEqual:want])) [bad addObject:QQMaskedAccount(u)];
            }
            if (bad.count) {
                prefsOK = NO;
                [log appendFormat:@"QQ preference read-back failed: %@ (file %@)\n",
                 [bad componentsJoinedByString:@", "], SGFileStateDescription(prefsPath)];
            } else {
                [log appendFormat:@"QQ preferences updated and verified (%lu accounts, file %@)\n",
                 (unsigned long)prefChanged, SGFileStateDescription(prefsPath)];
            }
        }
        if (!prefsOK) {
            BOOL restored = pd.length ? SGWritePreserve(prefsPath, pd) : NO;
            if (!pd.length) {
                NSError *removeError = nil;
                restored = [[NSFileManager defaultManager] removeItemAtPath:prefsPath
                                                                       error:&removeError];
                if (!restored)
                    [log appendFormat:@"preference rollback remove failed: %@\n",
                     removeError.localizedDescription];
            } else if (!restored) {
                [log appendFormat:@"preference rollback write failed: %@\n",
                 SGLastFileError() ?: @"?"];
            }
            for (NSDictionary *rollback in mmkvRollbacks) {
                SGWritePreserve(rollback[@"path"], rollback[@"data"]);
                SGWritePreserve([rollback[@"path"] stringByAppendingString:@".crc"], rollback[@"meta"]);
            }
            [log appendString:@"rolled back preferences and legacy MMKV\n"];
        }
    } else {
        [log appendString:@"QQ preferences already at target, no write needed\n"];
    }
    WCReleaseAccess(token);

    NSUInteger totalChanged = prefChanged + mmkvChanged;
    [log appendFormat:@"result: preference changed=%lu, mmkv changed=%lu, mmkv warnings=%lu, failed=%lu\n",
     (unsigned long)prefChanged, (unsigned long)mmkvChanged,
     (unsigned long)mmkvWarnings, (unsigned long)failed];
    if (!prefsOK || failed) {
        return SGMakeResult(NO,
                            prefsOK ? @"QQ 液态玻璃部分写入失败，请查看诊断"
                                    : @"QQ 偏好写入失败，已回滚",
                            [NSString stringWithFormat:@"qq-write-failed: changed=%lu failed=%lu\n%@",
                             (unsigned long)totalChanged, (unsigned long)failed, log],
                            nil);
    }
    NSString *msg;
    if (totalChanged == 0) {
        msg = enabled ? @"QQ 液态玻璃已是开启状态，请重新启动 QQ" : @"QQ 液态玻璃已是关闭状态";
    } else {
        msg = enabled ? @"已开启，请重新启动 QQ（QQ 9.3.95 需 iOS 27 及以上）"
                      : @"已关闭，请重新启动 QQ";
    }
    return SGMakeResult(YES, msg,
                        [NSString stringWithFormat:@"ok\n%@", log], @(enabled));
}

@end
