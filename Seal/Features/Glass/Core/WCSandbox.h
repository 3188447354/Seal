// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  WCSandbox.h
//  沙盒扩展获取（只走 hotd0g）+ 微信数据容器定位。
//  移植自 WCLab（huami1314/WCLab，GPL-3.0-only）Sources/Core/WCSandbox.h。
//  Seal 适配：剥掉旧通道路由、App Group 选择、外部 Token 导入、
//  选中容器与诊断导出，只保留微信列举 / mmexpt 定位 / 缓存锁定 / 进程检测。
//  本头只给核心层内部用，不进 Swift 桥接头。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 为 path 申请沙盒扩展（hotd0g；已在沙盒外可直接访问时返回哨兵 handle）。
/// 成功返回 handle（>=0，用 WCReleaseAccess 释放），失败返回 -1。
/// method 输出结果说明 / 失败原因（含分类关键词），用于诊断。
int64_t WCGrantAccess(NSString *path, NSString *_Nullable *_Nullable method);

/// 释放 WCGrantAccess 拿到的 handle（哨兵 handle 无操作）。
void WCReleaseAccess(int64_t handle);

/// 进程是否在运行（用于拒绝在微信 / QQ 运行中写缓存）。
BOOL WCProcessIsRunning(NSString *name);

/// 给 mmexpt 下的两个缓存文件加/去 UF_IMMUTABLE，防止微信启动后把实验表写回覆盖。
/// 调用时须已持有覆盖 dir 的扩展（或本来就在沙盒外）。
BOOL WCSetCacheFilesLocked(NSString *dir, BOOL locked);

/// 两个缓存文件当前是否带 UF_IMMUTABLE（任一带锁即 YES）。
BOOL WCCacheFilesLocked(NSString *dir);

/// 一个已安装的微信（含多开分身）。
@interface WCWeChatApp : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *containerPath;
@end

/// 列出所有微信（含多开）：直接枚举容器 → LaunchServices 列举 →
/// SpringBoardServices → LaunchServices 数据库 → 容器树逃逸后直接枚举，
/// 逐级兜底；按安装包 / 容器特征认，不只看 Bundle ID。
NSArray<WCWeChatApp *> *WCWeChatApps(void);

/// 在指定微信容器里找 mmexpt 目录（多账号时可有多个）。
/// 找不到返回空数组，diagnostic 说明 grant 结果与搜索情况。
NSArray<NSString *> *WCExptDirectoriesInContainer(NSString *container,
                                                  NSString *_Nullable *_Nullable diagnostic);

NS_ASSUME_NONNULL_END
