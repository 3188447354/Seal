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
//  首次修改前按账号备份，关闭时还原原始状态（原本不存在则删除）。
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

static NSMutableDictionary *QQLoadMutablePlist(NSData *_Nullable data, NSPropertyListFormat *fmt) {
    *fmt = NSPropertyListBinaryFormat_v1_0;
    if (!data.length) return [NSMutableDictionary dictionary];
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListMutableContainersAndLeaves
                                                        format:fmt error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? [obj mutableCopy] : [NSMutableDictionary dictionary];
}

/// 定位容器 + 申请扩展。成功返回容器路径并置 *outToken（调用方负责释放）；
/// 失败返回 nil 并置 *outResult 为可直接返回的失败结果。
static NSString *_Nullable QQOpenContainer(NSString *bundleID, int64_t *outToken,
                                           SealGlassResult *_Nullable *_Nullable outResult) {
    *outToken = -1;
    if (!SGIsWellFormedBundleID(bundleID)) {
        if (outResult) *outResult = SGMakeResult(NO, @"QQ 标识无效",
                                                 @"qq-account-not-found: malformed bundle ID", nil);
        return nil;
    }
    NSString *diag = nil;
    NSString *container = SGContainerPathForBundleID(bundleID, &diag);
    if (!container.length) {
        NSString *keyword = diag.length ? diag : @"qq-account-not-found: container not found";
        if (![keyword containsString:@"carrier"] && ![keyword containsString:@"hotd0g-unavailable"]) {
            keyword = [NSString stringWithFormat:@"qq-account-not-found: %@", keyword];
        }
        if (outResult) *outResult = SGMakeResult(NO, @"未找到 QQ 数据目录，请确认已安装并启动过 QQ",
                                                 keyword, nil);
        return nil;
    }
    NSString *method = nil;
    int64_t token = WCGrantAccess(container, &method);
    if (token < 0) {
        if (outResult) *outResult = SGMakeResult(NO, @"无法访问 QQ 数据目录",
                                                 method ?: @"hotd0g-unavailable: grant failed", nil);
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
    [log appendFormat:@"QQ container (%@): %@\n", bundleID, container];
    NSString *prefsPath = QQPrefsPath(container, bundleID);
    NSData *pd = SGReadData(prefsPath);
    NSDictionary *prefs = pd.length
        ? [NSPropertyListSerialization propertyListWithData:pd options:NSPropertyListImmutable format:NULL error:nil]
        : nil;
    if (![prefs isKindOfClass:NSDictionary.class]) prefs = @{};

    NSMutableArray<NSString *> *accounts = [NSMutableArray array];
    for (NSString *u in QQPrefAccounts(prefs)) if (![accounts containsObject:u]) [accounts addObject:u];
    NSDictionary<NSString *, NSURL *> *storageMap = QQStorageMap(container);
    for (NSString *u in storageMap) if (![accounts containsObject:u]) [accounts addObject:u];
    [accounts sortUsingSelector:@selector(compare:)];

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
        [log appendFormat:@"account %@: preference=%@%@, legacy MMKV=%@%@\n", uin,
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
    [log appendFormat:@"QQ container (%@): %@\n", bundleID, container];
    NSString *prefsPath = QQPrefsPath(container, bundleID);
    NSData *pd = SGReadData(prefsPath);
    NSPropertyListFormat fmt = NSPropertyListBinaryFormat_v1_0;
    NSMutableDictionary *newPrefs = QQLoadMutablePlist(pd, &fmt);
    NSDictionary<NSString *, NSURL *> *storageMap = QQStorageMap(container);

    NSMutableArray<NSString *> *accounts = [NSMutableArray array];
    for (NSString *u in QQPrefAccounts(newPrefs)) if (![accounts containsObject:u]) [accounts addObject:u];
    for (NSString *u in storageMap) if (![accounts containsObject:u]) [accounts addObject:u];
    [accounts sortUsingSelector:@selector(compare:)];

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

    // 备份按 Bundle ID 分目录，多开 QQ 互不覆盖。
    NSString *backup = [[SGBackupRoot() stringByAppendingPathComponent:@"QQ"]
                        stringByAppendingPathComponent:bundleID];
    NSMutableArray<NSString *> *prefAffected = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *mmkvRollbacks = [NSMutableArray array];
    NSUInteger prefChanged = 0, mmkvChanged = 0, failed = 0;

    for (NSString *uin in accounts) {
        NSString *pk = [kQQKeyPrefix stringByAppendingString:uin];
        id oldPref = newPrefs[pk];
        NSURL *storage = storageMap[uin];

        NSData *d = nil, *m = nil;
        NSMutableDictionary *entries = nil;
        NSString *decodeErr = nil;
        if (storage) {
            d = SGReadData(storage.path);
            m = SGReadData([storage.path stringByAppendingString:@".crc"]);
            if (!d.length || !m.length || !QQKVDecode(d, m, &entries, &decodeErr)) {
                entries = nil;
                if (!decodeErr) decodeErr = @"文件缺失";
            }
        }
        NSData *oldMMKV = entries[kQQKeySwitch];
        if (oldMMKV.length != 1) oldMMKV = nil;

        NSString *bdir = [backup stringByAppendingPathComponent:uin];
        NSString *origPath = [bdir stringByAppendingPathComponent:@"OriginalSettings.plist"];
        NSData *od = SGReadData(origPath);
        NSDictionary *orig = od.length
            ? [NSPropertyListSerialization propertyListWithData:od options:0 format:NULL error:nil]
            : nil;
        if (![orig isKindOfClass:NSDictionary.class]) orig = nil;
        if (orig && orig[@"container"] && ![orig[@"container"] isEqual:container]) {
            [log appendFormat:@"account %@: backup belongs to another install, ignoring it\n", uin];
            orig = nil;
        }

        // 目标状态：开启写开；关闭还原备份的原始状态（无备份按默认关处理）。
        id targetPref = nil;
        BOOL removePref = NO;
        NSData *targetMMKV = nil;
        BOOL removeMMKV = NO;
        if (enabled) {
            targetPref = @YES;
            if (oldMMKV) targetMMKV = [NSData dataWithBytes:"\x01" length:1];
        } else if (orig) {
            if ([orig[@"prefPresent"] boolValue] && orig[@"prefValue"]) targetPref = orig[@"prefValue"];
            else removePref = YES;
            if ([orig[@"mmkvPresent"] boolValue] &&
                [orig[@"mmkvValue"] isKindOfClass:NSData.class] &&
                [orig[@"mmkvValue"] length] == 1) {
                targetMMKV = orig[@"mmkvValue"];
            } else {
                removeMMKV = (oldMMKV != nil);
            }
        } else {
            removePref = YES;
            if (oldMMKV) targetMMKV = [NSData dataWithBytes:"\x00" length:1];
        }
        BOOL prefNeedsChange = removePref ? (oldPref != nil)
                                          : !(oldPref && [oldPref isEqual:targetPref]);
        BOOL mmkvNeedsChange = NO;
        if (storage && entries) {
            if (removeMMKV) mmkvNeedsChange = (oldMMKV != nil);
            else if (targetMMKV) mmkvNeedsChange = !(oldMMKV && [oldMMKV isEqualToData:targetMMKV]);
        }

        // 首次修改前建立备份（MMKV 原始文件 + 偏好原值）；备份失败中止该账号。
        if (!orig && (prefNeedsChange || mmkvNeedsChange)) {
            [[NSFileManager defaultManager] createDirectoryAtPath:bdir
                                      withIntermediateDirectories:YES attributes:nil error:nil];
            BOOL backupOK = YES;
            if (d.length && m.length) {
                backupOK = SGWriteData([bdir stringByAppendingPathComponent:@"UnitedConfig.storage.orig"], d) &&
                           SGWriteData([bdir stringByAppendingPathComponent:@"UnitedConfig.storage.orig.crc"], m);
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
            backupOK = backupOK && odb.length && SGWriteData(origPath, odb);
            if (!backupOK) {
                [log appendFormat:@"account %@: backup failed, account left unchanged\n", uin];
                failed++;
                continue;
            }
            [log appendFormat:@"account %@: original settings backed up\n", uin];
        }

        // 1) 9.3.95 主开关：偏好键（先改内存字典，全部账号处理完统一落盘）
        if (prefNeedsChange) {
            if (removePref) {
                [newPrefs removeObjectForKey:pk];
                [log appendFormat:@"account %@: preference %@ removed\n", uin, pk];
            } else {
                newPrefs[pk] = targetPref;
                [log appendFormat:@"account %@: preference %@ -> %@\n", uin, pk,
                 [targetPref boolValue] ? @"on" : @"off"];
            }
            [prefAffected addObject:uin];
            prefChanged++;
        } else {
            [log appendFormat:@"account %@: preference already at target\n", uin];
        }

        // 2) 旧版 MMKV 兼容键双写（解码不了只跳过并注明，不算失败）
        if (!storage) {
            [log appendFormat:@"account %@: no legacy MMKV storage, skipping dual-write\n", uin];
        } else if (!entries) {
            [log appendFormat:@"account %@: legacy MMKV unreadable (%@), skipping dual-write\n",
             uin, decodeErr ?: @"unknown"];
        } else if (!mmkvNeedsChange) {
            [log appendFormat:@"account %@: legacy MMKV already at target\n", uin];
        } else {
            NSData *nd = nil, *nm = nil;
            NSString *e2 = nil;
            BOOL did = NO;
            if (!QQKVSetEntry(d, m, kQQKeySwitch, removeMMKV ? nil : targetMMKV, &nd, &nm, &did, &e2)) {
                [log appendFormat:@"account %@: legacy MMKV encode failed (%@)\n", uin, e2 ?: @"?"];
                failed++;
            } else if (did) {
                BOOL wok = SGWritePreserve(storage.path, nd) &&
                           SGWritePreserve([storage.path stringByAppendingString:@".crc"], nm);
                NSMutableDictionary *chk = nil;
                NSString *e3 = nil;
                if (wok) {
                    NSData *rd = SGReadData(storage.path);
                    NSData *rm = SGReadData([storage.path stringByAppendingString:@".crc"]);
                    NSData *got = nil;
                    if (rd.length && rm.length && QQKVDecode(rd, rm, &chk, &e3)) got = chk[kQQKeySwitch];
                    wok = removeMMKV ? (got == nil) : [targetMMKV isEqualToData:got];
                }
                if (!wok) {
                    [log appendFormat:@"account %@: legacy MMKV write verification failed (%@), rolled back\n",
                     uin, e3 ?: @"read-back mismatch"];
                    SGWritePreserve(storage.path, d);
                    SGWritePreserve([storage.path stringByAppendingString:@".crc"], m);
                    failed++;
                } else {
                    [log appendFormat:@"account %@: legacy MMKV switch synced\n", uin];
                    [mmkvRollbacks addObject:@{@"path": storage.path, @"data": d, @"meta": m}];
                    mmkvChanged++;
                }
            }
        }
    }

    // 写回 QQ 偏好并回读校验；失败则回滚偏好文件与已写的 MMKV。
    BOOL prefsOK = YES;
    if (prefChanged) {
        NSData *np = [NSPropertyListSerialization dataWithPropertyList:newPrefs format:fmt options:0 error:nil];
        if (!np.length || !SGWritePreserve(prefsPath, np)) {
            prefsOK = NO;
            [log appendString:@"QQ preference write failed\n"];
        } else {
            NSDictionary *chk = [NSPropertyListSerialization
                                 propertyListWithData:SGReadData(prefsPath) options:0 format:NULL error:nil];
            NSMutableArray<NSString *> *bad = [NSMutableArray array];
            for (NSString *u in prefAffected) {
                NSString *pk = [kQQKeyPrefix stringByAppendingString:u];
                id want = newPrefs[pk];
                id got = [chk isKindOfClass:NSDictionary.class] ? chk[pk] : nil;
                BOOL ok = want ? (got && [got isEqual:want]) : (got == nil);
                if (!ok) [bad addObject:u];
            }
            if (bad.count) {
                prefsOK = NO;
                [log appendFormat:@"QQ preference read-back failed: %@\n",
                 [bad componentsJoinedByString:@", "]];
            } else {
                [log appendFormat:@"QQ preferences updated and verified (%lu accounts)\n",
                 (unsigned long)prefChanged];
            }
        }
        if (!prefsOK) {
            if (pd.length) SGWritePreserve(prefsPath, pd);
            else [[NSFileManager defaultManager] removeItemAtPath:prefsPath error:nil];
            for (NSDictionary *rollback in mmkvRollbacks) {
                SGWritePreserve(rollback[@"path"], rollback[@"data"]);
                SGWritePreserve([rollback[@"path"] stringByAppendingString:@".crc"], rollback[@"meta"]);
            }
            [log appendString:@"rolled back preferences and legacy MMKV\n"];
        }
    }
    WCReleaseAccess(token);

    NSUInteger totalChanged = prefChanged + mmkvChanged;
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
                      : @"已关闭并还原原始设置，请重新启动 QQ";
    }
    return SGMakeResult(YES, msg,
                        [NSString stringWithFormat:@"ok\n%@", log], @(enabled));
}

@end
