// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabExptEngine.m
//  微信 mmexpt 实验缓存（PBCoder 双表）单键读写引擎。
//  移植自 WCLab（huami1314/WCLab，GPL-3.0-only）Sources/Core/WCLabExptEngine.m。
//  Seal 适配：剥掉全量读取 / 批量替换模式 / 手动备份 / 校验导出，
//  批量内存编码只作为单键写入的内部实现保留。
//

#import "WCLabExptEngine.h"
#import "ExptStore.h"

#include <stdint.h>
#include <string.h>
#include <stdlib.h>

const uint32_t WCLabSyntheticExptIdBase = 0x7F000001u;

static NSString *const kKeyCacheName  = @"exptappkey.cache";
static NSString *const kItemCacheName = @"exptappitem.cache";
static const NSUInteger kMaxContainerSize = 64 * 1024 * 1024;
static const NSUInteger kMaxBackups = 15;

@implementation WCLabKeyState
@end

@implementation WCLabWriteResult
@end

#pragma mark - Protobuf / PBCoder 基础原语

static inline void WCPBAppendVarint(NSMutableData *out, uint64_t value) {
    uint8_t buf[10];
    NSUInteger n = 0;
    do {
        uint8_t byte = (uint8_t)(value & 0x7F);
        value >>= 7;
        if (value) byte |= 0x80;
        buf[n++] = byte;
    } while (value);
    [out appendBytes:buf length:n];
}

static inline void WCPBAppendTag(NSMutableData *out, uint32_t field, uint32_t wireType) {
    WCPBAppendVarint(out, ((uint64_t)field << 3) | wireType);
}

static inline void WCPBAppendVarintField(NSMutableData *out, uint32_t field, uint64_t value) {
    WCPBAppendTag(out, field, 0);
    WCPBAppendVarint(out, value);
}

static inline void WCPBAppendBytesField(NSMutableData *out, uint32_t field, NSData *payload) {
    WCPBAppendTag(out, field, 2);
    WCPBAppendVarint(out, (uint64_t)payload.length);
    [out appendData:payload];
}

static inline void WCPBAppendBareElement(NSMutableData *out, NSData *payload) {
    WCPBAppendVarint(out, (uint64_t)payload.length);
    [out appendData:payload];
}

static BOOL WCReadVarint(const uint8_t *b, NSUInteger len, NSUInteger *off, uint64_t *out) {
    uint64_t value = 0;
    int shift = 0;
    while (*off < len) {
        uint8_t byte = b[(*off)++];
        value |= (uint64_t)(byte & 0x7F) << shift;
        if ((byte & 0x80) == 0) {
            *out = value;
            return YES;
        }
        shift += 7;
        if (shift > 63) return NO;
    }
    return NO;
}

static BOOL WCReadBareElement(const uint8_t *b, NSUInteger len, NSUInteger *off, NSData *_Nullable *_Nullable payload) {
    uint64_t size = 0;
    if (!WCReadVarint(b, len, off, &size)) return NO;
    if (size > len || *off + (NSUInteger)size > len) return NO;
    if (payload) {
        *payload = [NSData dataWithBytes:(b + *off) length:(NSUInteger)size];
    }
    *off += (NSUInteger)size;
    return YES;
}

typedef struct {
    BOOL hasHeader;
    uint64_t headerValue;
    NSUInteger headerLength;
} WCLabContainerHeader;

static BOOL WCParsePairs(const uint8_t *b,
                         NSUInteger len,
                         NSUInteger off,
                         NSMutableArray<NSData *> *_Nullable keys,
                         NSMutableArray<NSData *> *_Nullable values,
                         NSUInteger *_Nullable failOffset) {
    NSUInteger count = 0;
    while (off < len) {
        NSData *k = nil;
        NSData *v = nil;
        NSUInteger before = off;
        if (!WCReadBareElement(b, len, &off, keys ? &k : NULL)) {
            if (failOffset) *failOffset = before;
            return NO;
        }
        before = off;
        if (!WCReadBareElement(b, len, &off, values ? &v : NULL)) {
            if (failOffset) *failOffset = before;
            return NO;
        }
        if (keys && k) [keys addObject:k];
        if (values && v) [values addObject:v];
        count++;
        if (count > 500000) {
            if (failOffset) *failOffset = off;
            return NO;
        }
    }
    if (off != len) {
        if (failOffset) *failOffset = off;
        return NO;
    }
    return YES;
}

static NSString *WCHexPreview(NSData *data, NSUInteger maxBytes) {
    NSUInteger n = MIN(data.length, maxBytes);
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSMutableString *hex = [NSMutableString string];
    NSMutableString *ascii = [NSMutableString string];
    for (NSUInteger i = 0; i < n; i++) {
        [hex appendFormat:@"%02x ", b[i]];
        uint8_t c = b[i];
        [ascii appendFormat:@"%c", (c >= 0x20 && c < 0x7f) ? (char)c : '.'];
    }
    return [NSString stringWithFormat:@"%@| %@", hex, ascii];
}

static BOOL WCParseContainer(NSData *data,
                             NSMutableArray<NSData *> *_Nullable keys,
                             NSMutableArray<NSData *> *_Nullable values,
                             WCLabContainerHeader *_Nullable header,
                             NSString *_Nullable *_Nullable error) {
    if (!data) {
        if (error) *error = @"data is empty";
        return NO;
    }
    if (data.length > kMaxContainerSize) {
        if (error) *error = @"the file is larger than the 64 MB limit";
        return NO;
    }
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    WCLabContainerHeader h = {NO, 0, 0};

    if (len == 0) {
        h.hasHeader = YES;
        if (header) *header = h;
        return YES;
    }

    NSMutableArray<NSData *> *ks = keys ? [NSMutableArray array] : nil;
    NSMutableArray<NSData *> *vs = values ? [NSMutableArray array] : nil;
    NSUInteger failA = 0, failB = 0;

    // 变体 A：开头有容器长度头（微信实际格式）
    NSUInteger off = 0;
    uint64_t hv = 0;
    if (WCReadVarint(b, len, &off, &hv) && WCParsePairs(b, len, off, ks, vs, &failA)) {
        h.hasHeader = YES;
        h.headerValue = hv;
        h.headerLength = off;
        if (keys && ks) [keys addObjectsFromArray:ks];
        if (values && vs) [values addObjectsFromArray:vs];
        if (header) *header = h;
        return YES;
    }

    // 变体 B：无头纯裸序列（兼容模式）
    [ks removeAllObjects];
    [vs removeAllObjects];
    if (WCParsePairs(b, len, 0, ks, vs, &failB)) {
        if (keys && ks) [keys addObjectsFromArray:ks];
        if (values && vs) [values addObjectsFromArray:vs];
        if (header) *header = h;
        return YES;
    }

    if (error) {
        *error = [NSString stringWithFormat:
                  @"container structure check failed (with header: stopped at offset %lu; without header: stopped at offset %lu), file %lu bytes, header: %@",
                  (unsigned long)failA, (unsigned long)failB, (unsigned long)len, WCHexPreview(data, 32)];
    }
    return NO;
}

static NSData *WCEncodeContainer(NSArray<NSData *> *keys,
                                 NSArray<NSData *> *values,
                                 BOOL withHeader) {
    NSMutableData *body = [NSMutableData dataWithCapacity:keys.count * 32];
    NSUInteger n = MIN(keys.count, values.count);
    for (NSUInteger i = 0; i < n; i++) {
        WCPBAppendBareElement(body, keys[i]);
        WCPBAppendBareElement(body, values[i]);
    }
    if (!withHeader) return body;
    NSMutableData *out = [NSMutableData dataWithCapacity:body.length + 10];
    WCPBAppendVarint(out, (uint64_t)body.length);
    [out appendData:body];
    return out;
}

#pragma mark - MMExptItem 解析与原地字段补丁

/// 解析 exptArgs（field 6 payload）为字典（key -> value）。
static NSDictionary<NSString *, NSString *> *WCParseExptArgsDict(NSData *argsPayload) {
    if (!argsPayload.length) return @{};
    const uint8_t *b = (const uint8_t *)argsPayload.bytes;
    NSUInteger len = argsPayload.length;
    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *vs = [NSMutableArray array];
    if (!WCParsePairs(b, len, 0, ks, vs, NULL)) {
        [ks removeAllObjects];
        [vs removeAllObjects];
        NSUInteger off = 0;
        uint64_t hv = 0;
        if (!WCReadVarint(b, len, &off, &hv) || !WCParsePairs(b, len, off, ks, vs, NULL)) {
            return @{};
        }
    }
    NSMutableDictionary<NSString *, NSString *> *dict = [NSMutableDictionary dictionaryWithCapacity:ks.count];
    for (NSUInteger i = 0; i < ks.count; i++) {
        NSString *k = [[NSString alloc] initWithData:ks[i] encoding:NSUTF8StringEncoding];
        NSString *v = [[NSString alloc] initWithData:vs[i] encoding:NSUTF8StringEncoding];
        if (k) dict[k] = v ?: @"";
    }
    return dict;
}

static NSData *_Nullable WCExtractField6FromItem(NSData *item) {
    if (!item.length) return nil;
    const uint8_t *b = (const uint8_t *)item.bytes;
    NSUInteger len = item.length;
    NSUInteger off = 0;
    while (off < len) {
        uint64_t tag = 0;
        if (!WCReadVarint(b, len, &off, &tag)) return nil;
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            uint64_t v = 0;
            if (!WCReadVarint(b, len, &off, &v)) return nil;
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!WCReadVarint(b, len, &off, &size)) return nil;
            if (size > len || off + (NSUInteger)size > len) return nil;
            if (field == 6) {
                return [NSData dataWithBytes:(b + off) length:(NSUInteger)size];
            }
            off += (NSUInteger)size;
        } else if (wire == 5) {
            if (off + 4 > len) return nil;
            off += 4;
        } else if (wire == 1) {
            if (off + 8 > len) return nil;
            off += 8;
        } else {
            return nil;
        }
    }
    return nil;
}

/// 取 item 的 exptId（field 1）与 endTimeSec（field 5），用于挑选可复用的真实 item。
static BOOL WCItemInfo(NSData *item, uint32_t *outExptId, uint64_t *outEndTime) {
    if (!item.length) return NO;
    const uint8_t *b = (const uint8_t *)item.bytes;
    NSUInteger len = item.length, off = 0;
    uint32_t exptId = 0;
    uint64_t endTime = 0;
    BOOL sawId = NO;
    while (off < len) {
        uint64_t tag = 0;
        if (!WCReadVarint(b, len, &off, &tag)) return NO;
        uint32_t field = (uint32_t)(tag >> 3), wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            uint64_t v = 0;
            if (!WCReadVarint(b, len, &off, &v)) return NO;
            if (field == 1) { exptId = (uint32_t)v; sawId = YES; }
            else if (field == 5) { endTime = v; }
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!WCReadVarint(b, len, &off, &size)) return NO;
            if (size > len || off + (NSUInteger)size > len) return NO;
            off += (NSUInteger)size;
        } else if (wire == 5) {
            if (off + 4 > len) return NO;
            off += 4;
        } else if (wire == 1) {
            if (off + 8 > len) return NO;
            off += 8;
        } else {
            return NO;
        }
    }
    if (outExptId) *outExptId = exptId;
    if (outEndTime) *outEndTime = endTime;
    return sawId;
}

/// 仅更新 MMExptItem 的 field 6 (exptArgs) 中单个 key（value == nil 表示删除该 key），
/// 同时保留同一 item 内的其它兄弟 key 及所有其它 protobuf 字段。
/// resetTimes：写自己的键时把 start/endTimeSec 清零，保证实验不过期；
/// 借用别人的 item 时不能动它的有效期。
static NSData *_Nullable WCPatchItemExptArgs(NSData *item, NSString *targetKey, NSString *_Nullable newValue, BOOL resetTimes, BOOL *_Nullable outArgsEmpty) {
    if (!item.length || !targetKey.length) return nil;
    const uint8_t *b = (const uint8_t *)item.bytes;
    NSUInteger len = item.length;
    NSUInteger off = 0;

    NSMutableData *rebuilt = [NSMutableData dataWithCapacity:item.length + 64];
    BOOL sawField6 = NO;
    BOOL argsEmpty = NO;
    NSData *targetKeyBytes = [targetKey dataUsingEncoding:NSUTF8StringEncoding];
    NSData *newValBytes = newValue ? [newValue dataUsingEncoding:NSUTF8StringEncoding] : nil;

    while (off < len) {
        NSUInteger fieldStart = off;
        uint64_t tag = 0;
        if (!WCReadVarint(b, len, &off, &tag)) return nil;
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire = (uint32_t)(tag & 7);

        if (wire == 0) {
            uint64_t v = 0;
            if (!WCReadVarint(b, len, &off, &v)) return nil;
            if (newValue != nil && resetTimes && (field == 4 || field == 5)) {
                // 写入时强制 startTimeSec = 0, endTimeSec = 0，避免旧过期实验不生效
                WCPBAppendVarintField(rebuilt, field, 0);
            } else {
                [rebuilt appendBytes:(b + fieldStart) length:(off - fieldStart)];
            }
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!WCReadVarint(b, len, &off, &size)) return nil;
            if (size > len || off + (NSUInteger)size > len) return nil;
            NSData *payload = [NSData dataWithBytes:(b + off) length:(NSUInteger)size];
            off += (NSUInteger)size;

            if (field == 6) {
                sawField6 = YES;
                NSMutableArray<NSData *> *ks = [NSMutableArray array];
                NSMutableArray<NSData *> *vs = [NSMutableArray array];
                BOOL hasInnerHeader = NO;
                if (!WCParsePairs((const uint8_t *)payload.bytes, payload.length, 0, ks, vs, NULL)) {
                    [ks removeAllObjects];
                    [vs removeAllObjects];
                    NSUInteger innerOff = 0;
                    uint64_t hv = 0;
                    if (WCReadVarint((const uint8_t *)payload.bytes, payload.length, &innerOff, &hv) &&
                        WCParsePairs((const uint8_t *)payload.bytes, payload.length, innerOff, ks, vs, NULL)) {
                        hasInnerHeader = YES;
                    } else {
                        return nil;
                    }
                }

                BOOL found = NO;
                for (NSInteger i = (NSInteger)ks.count - 1; i >= 0; i--) {
                    if ([ks[(NSUInteger)i] isEqualToData:targetKeyBytes]) {
                        if (newValBytes != nil) {
                            vs[(NSUInteger)i] = newValBytes;
                            found = YES;
                        } else {
                            [ks removeObjectAtIndex:(NSUInteger)i];
                            [vs removeObjectAtIndex:(NSUInteger)i];
                        }
                    }
                }
                if (newValBytes != nil && !found) {
                    [ks addObject:targetKeyBytes];
                    [vs addObject:newValBytes];
                }
                argsEmpty = (ks.count == 0);
                NSData *newArgs = WCEncodeContainer(ks, vs, hasInnerHeader);
                WCPBAppendBytesField(rebuilt, 6, newArgs);
            } else {
                [rebuilt appendBytes:(b + fieldStart) length:(off - fieldStart)];
            }
        } else if (wire == 5) {
            if (off + 4 > len) return nil;
            off += 4;
            [rebuilt appendBytes:(b + fieldStart) length:(off - fieldStart)];
        } else if (wire == 1) {
            if (off + 8 > len) return nil;
            off += 8;
            [rebuilt appendBytes:(b + fieldStart) length:(off - fieldStart)];
        } else {
            return nil;
        }
    }

    if (!sawField6 && newValBytes != nil) {
        NSMutableData *args = [NSMutableData data];
        WCPBAppendBareElement(args, targetKeyBytes);
        WCPBAppendBareElement(args, newValBytes);
        WCPBAppendBytesField(rebuilt, 6, args);
        argsEmpty = NO;
    }

    if (outArgsEmpty) *outArgsEmpty = argsEmpty;
    return rebuilt;
}

/// 新建合成 MMExptItem（没有可复用真实 item 时）。
static NSData *WCEncodeItem(uint32_t exptId, NSString *key, NSString *value) {
    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    NSData *valBytes = [value dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];

    NSMutableData *args = [NSMutableData dataWithCapacity:keyBytes.length + valBytes.length + 8];
    WCPBAppendBareElement(args, keyBytes);
    WCPBAppendBareElement(args, valBytes);

    NSMutableData *item = [NSMutableData dataWithCapacity:args.length + 32];
    WCPBAppendVarintField(item, 1, exptId); // exptId
    WCPBAppendVarintField(item, 2, 0);      // groupId
    WCPBAppendVarintField(item, 3, 0);      // exptSeq
    WCPBAppendVarintField(item, 4, 0);      // startTimeSec = 0
    WCPBAppendVarintField(item, 5, 0);      // endTimeSec = 0
    WCPBAppendBytesField(item, 6, args);    // exptArgs
    WCPBAppendVarintField(item, 7, 0);      // exptType
    WCPBAppendVarintField(item, 8, 0);      // subType
    WCPBAppendVarintField(item, 10, 0);     // fromSystem = 0
    WCPBAppendVarintField(item, 11, 0);     // bucketSrc
    WCPBAppendVarintField(item, 13, 0);     // useFlag = 0
    return item;
}

#pragma mark - 备份与安全落盘

/// 备份目录里另存一份来源账号目录（WCExptBackupSourceFile），多账号时能对上来源。
static NSString *_Nullable WCLabBackupFiles(NSString *dir, NSData *keyData, NSData *itemData, NSMutableString *log) {
    NSString *root = [WCExptStore backupRoot];
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.dateFormat = @"yyyyMMdd-HHmmss";
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    NSString *baseStamp = [fmt stringFromDate:[NSDate date]];
    NSFileManager *fm = NSFileManager.defaultManager;

    NSString *stamp = baseStamp;
    NSString *folder = [root stringByAppendingPathComponent:stamp];
    int suffix = 1;
    while ([fm fileExistsAtPath:folder]) {
        stamp = [NSString stringWithFormat:@"%@-%d", baseStamp, suffix++];
        folder = [root stringByAppendingPathComponent:stamp];
    }

    if (![fm createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil]) {
        [log appendString:@"couldn't create the backup folder\n"];
        return nil;
    }

    NSString *keyBackup = [folder stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemBackup = [folder stringByAppendingPathComponent:kItemCacheName];
    if (![keyData writeToFile:keyBackup atomically:YES] ||
        ![itemData writeToFile:itemBackup atomically:YES]) {
        [log appendString:@"couldn't write the backup files\n"];
        return nil;
    }
    [dir writeToFile:[folder stringByAppendingPathComponent:WCExptBackupSourceFile]
          atomically:YES encoding:NSUTF8StringEncoding error:nil];

    // 清理过旧备份，保留最近 kMaxBackups 份（备份根是 Seal 专属目录，只清自己的）
    NSArray<NSString *> *all = [[fm contentsOfDirectoryAtPath:root error:nil]
                                sortedArrayUsingSelector:@selector(compare:)];
    for (NSUInteger i = 0; i + kMaxBackups < all.count; i++) {
        [fm removeItemAtPath:[root stringByAppendingPathComponent:all[i]] error:nil];
    }

    [log appendFormat:@"backed up the original cache to %@\n", stamp];
    return stamp;
}

/// 先备份，再先写 item 后写 key（防 key 悬空引用），每步回读校验，失败回滚。
static BOOL WCLabAtomicWritePair(NSString *dir,
                                 NSData *origKeyData,
                                 NSData *origItemData,
                                 NSData *_Nullable newKeyData,
                                 NSData *_Nullable newItemData,
                                 NSString *_Nullable *_Nullable outBackupName,
                                 NSMutableString *log) {
    NSString *stamp = WCLabBackupFiles(dir, origKeyData, origItemData, log);
    if (!stamp) return NO;
    if (outBackupName) *outBackupName = stamp;

    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];

    if (newItemData) {
        NSString *diag = nil;
        if (![WCExptStore writeData:newItemData toPath:itemPath diagnostic:&diag]) {
            [log appendFormat:@"couldn't write %@: %@\n", kItemCacheName, diag ?: @"unknown"];
            return NO;
        }
        NSData *check = [WCExptStore readFile:itemPath diagnostic:nil];
        if (![check isEqualToData:newItemData]) {
            [log appendFormat:@"%@ failed read-back verification and was rolled back\n", kItemCacheName];
            [WCExptStore writeData:origItemData toPath:itemPath diagnostic:nil];
            return NO;
        }
        [log appendFormat:@"%@ written and verified (%lu -> %lu B)\n",
         kItemCacheName, (unsigned long)origItemData.length, (unsigned long)newItemData.length];
    }

    if (newKeyData) {
        NSString *diag = nil;
        if (![WCExptStore writeData:newKeyData toPath:keyPath diagnostic:&diag]) {
            [log appendFormat:@"couldn't write %@: %@. Rolling back item\n", kKeyCacheName, diag ?: @"unknown"];
            if (newItemData) [WCExptStore writeData:origItemData toPath:itemPath diagnostic:nil];
            return NO;
        }
        NSData *check = [WCExptStore readFile:keyPath diagnostic:nil];
        if (![check isEqualToData:newKeyData]) {
            [log appendFormat:@"%@ failed read-back verification. Both tables were rolled back\n", kKeyCacheName];
            [WCExptStore writeData:origKeyData toPath:keyPath diagnostic:nil];
            if (newItemData) [WCExptStore writeData:origItemData toPath:itemPath diagnostic:nil];
            return NO;
        }
        [log appendFormat:@"%@ written and verified (%lu -> %lu B)\n",
         kKeyCacheName, (unsigned long)origKeyData.length, (unsigned long)newKeyData.length];
    }

    return YES;
}

#pragma mark - 内存编码（单键写入的内部实现）

/// 把 entries（实际只传一个键）合并进现有双表，输出新双表字节。
static BOOL WCApplyInMemory(NSDictionary<NSString *, NSString *> *entries,
                            NSData *keyData,
                            NSData *itemData,
                            NSData *_Nullable *_Nonnull outKeyData,
                            NSData *_Nullable *_Nonnull outItemData,
                            NSUInteger *_Nullable outAdded,
                            NSUInteger *_Nullable outUpdated,
                            NSString *_Nullable *_Nullable outStrategy,
                            NSString *_Nullable *_Nullable outError) {
    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    WCLabContainerHeader kh = {YES, 0, 0};
    WCLabContainerHeader ih = {YES, 0, 0};

    NSString *err = nil;
    if (!WCParseContainer(keyData, ks, kvs, &kh, &err)) {
        if (outError) *outError = [NSString stringWithFormat:@"%@: %@", kKeyCacheName, err];
        return NO;
    }
    if (!WCParseContainer(itemData, iks, ivs, &ih, &err)) {
        if (outError) *outError = [NSString stringWithFormat:@"%@: %@", kItemCacheName, err];
        return NO;
    }

    // 建 O(1) 索引表
    NSMutableDictionary<NSString *, NSNumber *> *keyIdxMap = [NSMutableDictionary dictionaryWithCapacity:ks.count + entries.count];
    for (NSUInteger i = 0; i < ks.count; i++) {
        NSString *k = [[NSString alloc] initWithData:ks[i] encoding:NSUTF8StringEncoding];
        if (k.length) keyIdxMap[k] = @(i);
    }

    NSMutableDictionary<NSString *, NSNumber *> *itemIdxMap = [NSMutableDictionary dictionaryWithCapacity:iks.count + entries.count];
    uint32_t nextSyntheticId = WCLabSyntheticExptIdBase;
    for (NSUInteger i = 0; i < iks.count; i++) {
        NSString *eid = [[NSString alloc] initWithData:iks[i] encoding:NSUTF8StringEncoding];
        if (eid.length) {
            itemIdxMap[eid] = @(i);
            unsigned long long num = strtoull(eid.UTF8String, NULL, 10);
            if (num >= nextSyntheticId && num < 0x7FFFFFFEu) {
                nextSyntheticId = (uint32_t)num + 1;
            }
        }
    }

    NSUInteger added = 0;
    NSUInteger updated = 0;
    NSArray<NSString *> *sortedKeys = [[entries allKeys] sortedArrayUsingSelector:@selector(compare:)];

    for (NSString *key in sortedKeys) {
        NSString *val = entries[key];
        if (!key.length || ![val isKindOfClass:NSString.class]) continue;

        NSNumber *existingKeyIdx = keyIdxMap[key];
        if (existingKeyIdx != nil) {
            NSUInteger kIdx = existingKeyIdx.unsignedIntegerValue;
            NSString *eid = [[NSString alloc] initWithData:kvs[kIdx] encoding:NSUTF8StringEncoding];
            NSNumber *existingItemIdx = eid.length ? itemIdxMap[eid] : nil;

            if (existingItemIdx != nil) {
                NSUInteger iIdx = existingItemIdx.unsignedIntegerValue;
                NSData *patched = WCPatchItemExptArgs(ivs[iIdx], key, val, YES, NULL);
                if (!patched) {
                    // 解析不了就整批放弃：重建 item 会丢掉同一 item 里其它实验的参数。
                    if (outError) *outError = [NSString stringWithFormat:@"can't parse the experiment entry for %@ (exptId=%@). Nothing was written", key, eid];
                    return NO;
                }
                ivs[iIdx] = patched;
            } else {
                // key 存在但 item 缺失，重新补回 item
                uint32_t eidNum = eid.length ? (uint32_t)strtoul(eid.UTF8String, NULL, 10) : 0;
                if (eidNum == 0) {
                    while (itemIdxMap[[NSString stringWithFormat:@"%u", nextSyntheticId]] != nil) {
                        nextSyntheticId++;
                    }
                    eidNum = nextSyntheticId++;
                    eid = [NSString stringWithFormat:@"%u", eidNum];
                    kvs[kIdx] = [eid dataUsingEncoding:NSUTF8StringEncoding];
                }
                NSData *newItem = WCEncodeItem(eidNum, key, val);
                itemIdxMap[eid] = @(iks.count);
                [iks addObject:[eid dataUsingEncoding:NSUTF8StringEncoding]];
                [ivs addObject:newItem];
            }
            updated++;
        } else {
            // 新 key：优先把参数挂到一条微信已经认可的 item 上（真实 exptId + 其它字段原样），
            // 微信若按 exptId 过滤未知实验，合成 ID 会被丢掉；复用现有 item 可以绕过这一点。
            BOOL reused = NO;
            if (entries.count == 1) {
                uint64_t now = (uint64_t)[NSDate date].timeIntervalSince1970;
                for (NSUInteger i = 0; i < ivs.count && !reused; i++) {
                    uint32_t donorId = 0;
                    uint64_t donorEnd = 0;
                    if (!WCItemInfo(ivs[i], &donorId, &donorEnd) || donorId == 0) continue;
                    if (donorEnd != 0 && donorEnd < now) continue;
                    NSString *donorEid = [[NSString alloc] initWithData:iks[i] encoding:NSUTF8StringEncoding];
                    if (!donorEid.length) continue;
                    NSData *patched = WCPatchItemExptArgs(ivs[i], key, val, NO, NULL);
                    if (!patched) continue;
                    ivs[i] = patched;
                    keyIdxMap[key] = @(ks.count);
                    [ks addObject:[key dataUsingEncoding:NSUTF8StringEncoding]];
                    [kvs addObject:[donorEid dataUsingEncoding:NSUTF8StringEncoding]];
                    if (outStrategy) *outStrategy = [NSString stringWithFormat:@"reused existing item (exptId=%@)", donorEid];
                    reused = YES;
                    added++;
                }
            }
            if (reused) continue;

            // 没有可复用的 item：分配唯一合成 exptId
            NSString *eid = [NSString stringWithFormat:@"%u", nextSyntheticId];
            while (itemIdxMap[eid] != nil) {
                nextSyntheticId++;
                eid = [NSString stringWithFormat:@"%u", nextSyntheticId];
            }
            uint32_t allocated = nextSyntheticId++;
            if (outStrategy && !*outStrategy) {
                *outStrategy = [NSString stringWithFormat:@"new synthetic item (exptId=%@)", eid];
            }
            NSData *eidBytes = [eid dataUsingEncoding:NSUTF8StringEncoding];
            NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
            NSData *itemBytes = WCEncodeItem(allocated, key, val);

            keyIdxMap[key] = @(ks.count);
            [ks addObject:keyBytes];
            [kvs addObject:eidBytes];

            itemIdxMap[eid] = @(iks.count);
            [iks addObject:eidBytes];
            [ivs addObject:itemBytes];
            added++;
        }
    }

    *outKeyData = WCEncodeContainer(ks, kvs, kh.hasHeader);
    *outItemData = WCEncodeContainer(iks, ivs, ih.hasHeader);
    if (outAdded) *outAdded = added;
    if (outUpdated) *outUpdated = updated;
    return YES;
}

#pragma mark - WCLabExptEngine 实现

@implementation WCLabExptEngine

+ (WCLabKeyState *)stateForKey:(NSString *)key inDirectory:(NSString *)dir {
    WCLabKeyState *state = [WCLabKeyState new];
    NSMutableString *log = [NSMutableString string];
    if (!key.length || !dir.length) {
        state.log = @"missing parameters";
        return state;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];
    NSString *kDiag = nil, *iDiag = nil;
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:&kDiag];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:&iDiag];
    if (!keyData || !itemData) {
        state.log = [NSString stringWithFormat:@"couldn't read the cache files (key: %@, item: %@)",
                     kDiag ?: @"ok", iDiag ?: @"ok"];
        return state;
    }

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    NSString *err = nil;
    if (!WCParseContainer(keyData, ks, kvs, NULL, &err) ||
        !WCParseContainer(itemData, iks, ivs, NULL, &err)) {
        state.log = [NSString stringWithFormat:@"couldn't parse the container: %@", err ?: @"unknown"];
        return state;
    }
    state.readable = YES;

    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSData *eidBytes = nil;
    for (NSUInteger i = 0; i < ks.count; i++) {
        if ([ks[i] isEqualToData:keyBytes]) {
            state.exists = YES;
            eidBytes = kvs[i];
            state.exptId = [[NSString alloc] initWithData:eidBytes encoding:NSUTF8StringEncoding];
            break;
        }
    }
    if (!state.exists) {
        [log appendFormat:@"%@ isn't in the local cache", key];
        state.log = log;
        return state;
    }

    for (NSUInteger i = 0; i < iks.count; i++) {
        if ([iks[i] isEqualToData:eidBytes]) {
            state.itemBytes = ivs[i];
            break;
        }
    }
    if (state.itemBytes) {
        NSData *f6 = WCExtractField6FromItem(state.itemBytes);
        if (f6) {
            state.value = WCParseExptArgsDict(f6)[key];
        }
    }
    [log appendFormat:@"%@ -> exptId=%@, value=%@", key, state.exptId ?: @"?", state.value ?: @"(nil)"];
    state.log = log;
    return state;
}

+ (WCLabWriteResult *)writeKey:(NSString *)key
                         value:(NSString *)value
                   inDirectory:(NSString *)dir {
    WCLabWriteResult *result = [WCLabWriteResult new];
    NSMutableString *log = [NSMutableString string];
    result.ok = NO;

    if (!key.length || !value.length || !dir.length) {
        result.log = @"missing parameters";
        return result;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];
    NSString *kDiag = nil, *iDiag = nil;
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:&kDiag];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:&iDiag];
    if (!keyData || !itemData) {
        // 缓存文件不存在说明还没登录/没生成实验表，不凭空造一份双表。
        result.log = [NSString stringWithFormat:@"couldn't read the cache files (key: %@, item: %@)",
                      kDiag ?: @"ok", iDiag ?: @"ok"];
        return result;
    }

    NSData *newKeyData = nil;
    NSData *newItemData = nil;
    NSUInteger added = 0, updated = 0;
    NSString *err = nil;
    NSString *strategy = nil;
    if (!WCApplyInMemory(@{key: value}, keyData, itemData,
                         &newKeyData, &newItemData, &added, &updated, &strategy, &err)) {
        result.log = err ?: @"encoding failed";
        return result;
    }

    [log appendFormat:@"write %@=%@ (%lu new / %lu overwritten)\n",
     key, value, (unsigned long)added, (unsigned long)updated];
    if (strategy.length) [log appendFormat:@"write method: %@\n", strategy];

    NSString *backupName = nil;
    if (!WCLabAtomicWritePair(dir, keyData, itemData, newKeyData, newItemData, &backupName, log)) {
        result.log = log;
        return result;
    }

    result.ok = YES;
    result.addedCount = added;
    result.updatedCount = updated;
    result.strategy = strategy;
    result.backupName = backupName;
    result.log = log;
    return result;
}

+ (WCLabWriteResult *)restoreKey:(NSString *)key
                          exptId:(nullable NSString *)exptId
                       itemBytes:(nullable NSData *)itemBytes
                     inDirectory:(NSString *)dir {
    WCLabWriteResult *result = [WCLabWriteResult new];
    NSMutableString *log = [NSMutableString string];
    result.ok = NO;

    if (!key.length || !dir.length) {
        result.log = @"missing parameters";
        return result;
    }

    NSString *keyPath = [dir stringByAppendingPathComponent:kKeyCacheName];
    NSString *itemPath = [dir stringByAppendingPathComponent:kItemCacheName];
    NSString *kDiag = nil, *iDiag = nil;
    NSData *keyData = [WCExptStore readFile:keyPath diagnostic:&kDiag];
    NSData *itemData = [WCExptStore readFile:itemPath diagnostic:&iDiag];
    if (!keyData || !itemData) {
        result.log = [NSString stringWithFormat:@"couldn't read the cache files (key: %@, item: %@)",
                      kDiag ?: @"ok", iDiag ?: @"ok"];
        return result;
    }

    NSMutableArray<NSData *> *ks = [NSMutableArray array];
    NSMutableArray<NSData *> *kvs = [NSMutableArray array];
    NSMutableArray<NSData *> *iks = [NSMutableArray array];
    NSMutableArray<NSData *> *ivs = [NSMutableArray array];
    WCLabContainerHeader kh = {YES, 0, 0}, ih = {YES, 0, 0};
    NSString *err = nil;
    if (!WCParseContainer(keyData, ks, kvs, &kh, &err) ||
        !WCParseContainer(itemData, iks, ivs, &ih, &err)) {
        result.log = [NSString stringWithFormat:@"structure check failed, refused: %@", err ?: @"unknown"];
        return result;
    }

    NSData *keyBytes = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSData *resolvedEidBytes = exptId.length ? [exptId dataUsingEncoding:NSUTF8StringEncoding] : nil;

    // 若未传入 exptId，则从当前 key 表中查找
    if (!resolvedEidBytes) {
        for (NSUInteger i = 0; i < ks.count; i++) {
            if ([ks[i] isEqualToData:keyBytes]) {
                resolvedEidBytes = kvs[i];
                break;
            }
        }
    }

    NSData *newKeyData = nil;
    NSData *newItemData = nil;

    if (itemBytes == nil) {
        // 移除该 key
        NSUInteger removedKeys = 0;
        for (NSInteger i = (NSInteger)ks.count - 1; i >= 0; i--) {
            if ([ks[(NSUInteger)i] isEqualToData:keyBytes]) {
                [ks removeObjectAtIndex:(NSUInteger)i];
                [kvs removeObjectAtIndex:(NSUInteger)i];
                removedKeys++;
            }
        }
        // 检查是否还有其它 key 引用同一个 exptId
        BOOL eidStillReferenced = NO;
        if (resolvedEidBytes) {
            for (NSUInteger i = 0; i < kvs.count; i++) {
                if ([kvs[i] isEqualToData:resolvedEidBytes]) {
                    eidStillReferenced = YES;
                    break;
                }
            }
        }
        NSUInteger removedItems = 0;
        BOOL patchedSharedItem = NO;
        if (resolvedEidBytes) {
            for (NSInteger i = (NSInteger)iks.count - 1; i >= 0; i--) {
                if ([iks[(NSUInteger)i] isEqualToData:resolvedEidBytes]) {
                    if (eidStillReferenced) {
                        BOOL empty = NO;
                        NSData *patched = WCPatchItemExptArgs(ivs[(NSUInteger)i], key, nil, NO, &empty);
                        if (patched && !empty) {
                            ivs[(NSUInteger)i] = patched;
                            patchedSharedItem = YES;
                        }
                    } else {
                        [iks removeObjectAtIndex:(NSUInteger)i];
                        [ivs removeObjectAtIndex:(NSUInteger)i];
                        removedItems++;
                    }
                }
            }
        }
        if (removedKeys == 0 && removedItems == 0 && !patchedSharedItem) {
            result.ok = YES;
            result.log = [NSString stringWithFormat:@"%@ is no longer in the cache, nothing to restore", key];
            return result;
        }
        result.removedCount = removedKeys;
        [log appendFormat:@"removed %@ (%lu from the key table, %lu from the item table)\n",
         key, (unsigned long)removedKeys, (unsigned long)removedItems];
        newKeyData = WCEncodeContainer(ks, kvs, kh.hasHeader);
        newItemData = WCEncodeContainer(iks, ivs, ih.hasHeader);
    } else {
        if (!resolvedEidBytes.length) {
            result.log = @"restore failed: the original exptId is missing";
            return result;
        }
        NSUInteger itemIdx = NSNotFound;
        for (NSUInteger i = 0; i < iks.count; i++) {
            if ([iks[i] isEqualToData:resolvedEidBytes]) { itemIdx = i; break; }
        }
        if (itemIdx == NSNotFound) {
            [iks addObject:resolvedEidBytes];
            [ivs addObject:itemBytes];
        } else {
            ivs[itemIdx] = itemBytes;
        }
        newItemData = WCEncodeContainer(iks, ivs, ih.hasHeader);

        BOOL keyFound = NO;
        for (NSUInteger i = 0; i < ks.count; i++) {
            if ([ks[i] isEqualToData:keyBytes]) {
                kvs[i] = resolvedEidBytes;
                keyFound = YES;
                break;
            }
        }
        if (!keyFound) {
            [ks addObject:keyBytes];
            [kvs addObject:resolvedEidBytes];
        }
        newKeyData = WCEncodeContainer(ks, kvs, kh.hasHeader);
        result.updatedCount = 1;
        [log appendFormat:@"restored %@ to the original item (%lu bytes)\n",
         key, (unsigned long)itemBytes.length];
    }

    NSString *backupName = nil;
    if (!WCLabAtomicWritePair(dir, keyData, itemData, newKeyData, newItemData, &backupName, log)) {
        result.log = log;
        return result;
    }

    result.ok = YES;
    result.backupName = backupName;
    result.log = log;
    return result;
}

@end
