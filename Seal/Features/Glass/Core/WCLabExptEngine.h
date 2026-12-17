// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCLabExptEngine.h
//  微信 mmexpt 实验缓存（PBCoder 双表）单键读写引擎。
//  移植自 WCLab（huami1314/WCLab，GPL-3.0-only）Sources/Core/WCLabExptEngine.h。
//  Seal 适配：只保留单键查询 / 写入 / 还原（剥掉全量读取、批量替换、
//  手动备份与校验导出）；本头只给核心层内部用，不进 Swift 桥接头，
//  Swift 侧只能经 SealGlassCore 改固定的液态玻璃键。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// WCLab 分配的合成 exptId 起始值（正 32 位整数，与微信服务端下发 ID 隔离）。
extern const uint32_t WCLabSyntheticExptIdBase;

@interface WCLabKeyState : NSObject
/// 两个缓存文件都读到并解析成功（与 key 是否存在无关）。
@property (nonatomic) BOOL readable;
@property (nonatomic) BOOL exists;
@property (nonatomic, copy, nullable) NSString *exptId;
@property (nonatomic, copy, nullable) NSData *itemBytes;
@property (nonatomic, copy, nullable) NSString *value;
@property (nonatomic, copy) NSString *log;
@end

@interface WCLabWriteResult : NSObject
@property (nonatomic) BOOL ok;
@property (nonatomic) NSUInteger addedCount;
@property (nonatomic) NSUInteger updatedCount;
@property (nonatomic) NSUInteger removedCount;
@property (nonatomic, copy, nullable) NSString *backupName;
@property (nonatomic, copy) NSString *log;
/// 本次新增 key 用的写入策略（复用已有 item / 新建合成 item），便于诊断。
@property (nonatomic, copy, nullable) NSString *strategy;
@end

@interface WCLabExptEngine : NSObject

/// 查询单个 key 的当前状态（含原始 item 字节，便于关闭开关时精确还原）。
+ (WCLabKeyState *)stateForKey:(NSString *)key inDirectory:(NSString *)dir;

/// 幂等写入单个 key=value（写入前备份两个缓存文件，写入后回读校验）：
/// - 若 key 已存在，仅修改其所属 MMExptItem 的 exptArgs 中该 key，保留同 item 内的其他兄弟 key；
/// - 若 key 不存在，优先挂到一条未过期的真实 item 上，否则分配合成 exptId
///   (>= WCLabSyntheticExptIdBase) 并写入两个缓存文件。
+ (WCLabWriteResult *)writeKey:(NSString *)key
                         value:(NSString *)value
                   inDirectory:(NSString *)dir;

/// 还原单个 key（写入前备份，写入后回读校验）：
/// - itemBytes 为 nil 表示原本不存在，从两个 map 中安全移除（若 item 中还有兄弟 key 则只删该 key）；
/// - itemBytes 非 nil 则把 item 恢复为原始字节并确保 key 映射存在。
+ (WCLabWriteResult *)restoreKey:(NSString *)key
                          exptId:(nullable NSString *)exptId
                       itemBytes:(nullable NSData *)itemBytes
                     inDirectory:(NSString *)dir;

@end

NS_ASSUME_NONNULL_END
