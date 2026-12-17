// SPDX-License-Identifier: GPL-3.0
//
//  SealGlassInternal.h
//  核心层内部共享：按 Bundle ID 定位容器、签名标识检查、文件辅助。
//  容器定位移植自 GlassForSlabs（VincentGan260/GlassForSlabs，GPL-3.0）
//  ZBBackend 的 LSApplicationProxy / container_query / 容器列表扫描路径，
//  grant 统一走 hotd0g（WCGrantAccess），不带旧通道混合路由。
//  本头只给核心层内部用，不进 Swift 桥接头。
//

#import <Foundation/Foundation.h>
#import "SealGlassCore.h"

NS_ASSUME_NONNULL_BEGIN

/// Bundle ID 形态校验（字母数字与 . - _，含至少一个点）。
BOOL SGIsWellFormedBundleID(NSString *_Nullable bundleID);

/// 按 Bundle ID 定位数据容器：缓存 → 容器列表扫描（hotd0g grant 后读
/// metadata）→ LSApplicationProxy → container_query → LaunchServices 数据库。
/// 失败返回 nil，diagnostic 含分类关键词或 "container not found"。
NSString *_Nullable SGContainerPathForBundleID(NSString *bundleID,
                                              NSString *_Nullable *_Nullable diagnostic);

/// 本 App 生效签名里的 application-identifier（取不到返回 nil）。
NSString *_Nullable SGApplicationIdentifier(void);

/// 签名形态不支持时返回含 "application-identifier" 的说明，否则 nil。
/// 不支持 = 标识缺失 / 通配 / 与本 App Bundle ID 不匹配。
NSString *_Nullable SGSignatureDiagnostic(void);

/// 备份根目录（Documents/Backups/SealGlass），不存在则创建。
NSString *SGBackupRoot(void);

NSData *_Nullable SGReadData(NSString *path);
BOOL SGWriteData(NSString *path, NSData *data);
/// 原子写（同目录临时文件 + rename），保留原文件权限；冻结文件与冻结的
/// 父目录先解冻（rename 替换冻结文件 / 在冻结目录建临时文件都会 EPERM）。
BOOL SGWritePreserve(NSString *path, NSData *data);
BOOL SGFileExists(NSString *path);

/// 最近一次 SGReadData / SGWriteData / SGWritePreserve 失败的底层原因
/// （步骤 + errno + strerror）。核心层操作由 SGCoreLock 串行化，
/// 调用方在失败后立即取用；成功不清除，避免覆盖更早的失败现场。
NSString *_Nullable SGLastFileError(void);

/// 文件状态摘要（存在性 / 大小 / 权限 / immutable 标志），不含路径，
/// 供诊断日志定位「写后被锁 / 只读」类二次写入失败。
NSString *SGFileStateDescription(NSString *path);

/// 丢弃某 Bundle ID 的容器路径缓存（容器 UUID 变化后缓存会指向旧容器，
/// grant 打开失败时调用方清缓存重定位一次，不要让旧路径永久挡路）。
void SGInvalidateContainerCache(NSString *bundleID);

/// 丢弃所有指向该容器路径的缓存（微信按路径操作、不知道 Bundle ID 时用）。
void SGInvalidateContainerCacheForPath(NSString *containerPath);

/// 容器 metadata 里登记的 Bundle ID；读不到返回 nil（沙盒未放行时常见，
/// nil 只表示没法核对，不表示容器不对）。
NSString *_Nullable SGContainerMetadataIdentifier(NSString *containerPath);

/// 设备上实际安装的该 Bundle ID 应用版本；问不到返回 nil。
NSString *_Nullable SGAppVersionForBundleID(NSString *bundleID);

/// 统一构造结果（message / diagnostic 为空时填空串）。
SealGlassResult *SGMakeResult(BOOL ok, NSString *message,
                              NSString *_Nullable diagnostic,
                              NSNumber *_Nullable enabled);

NS_ASSUME_NONNULL_END
