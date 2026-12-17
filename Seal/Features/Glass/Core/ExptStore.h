// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 huamidev
//
//  ExptStore.h
//  微信 mmexpt 实验缓存文件的读写与备份目录。
//  移植自 WCLab（huami1314/WCLab，GPL-3.0-only）Sources/Core/ExptStore.h。
//
//  目标路径（由微信 8.0.81 反汇编确认）：
//    <微信 Data 容器>/Library/Caches/<MD5(用户名)>/mmexpt/
//      exptappkey.cache   key -> exptId
//      exptappitem.cache  exptId -> MMExptItem（值在 exptArgs）
//
//  读写在沙盒扩展保护下进行：先试直接打开（上层已持有容器扩展或在沙盒外），
//  被沙盒拦下时再为所在目录申请 hotd0g 扩展、操作完即释放。
//  Seal 适配：剥掉备份列表 / 还原入口（还原走 SealGlassCore 的原始状态快照），
//  备份根改为 Seal 专属子目录，避免与其它备份互相清理。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 备份目录里记录来源账号目录的文件名。
extern NSString *const WCExptBackupSourceFile;

@interface WCExptStore : NSObject

/// 读取文件内容。
+ (nullable NSData *)readFile:(NSString *)path diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 写入文件内容（整文件覆盖）。
+ (BOOL)writeData:(NSData *)data toPath:(NSString *)path diagnostic:(NSString *_Nullable *_Nullable)diag;

/// 备份根目录（App 沙盒 Documents/Backups/SealGlass/WeChatExpt）。
+ (NSString *)backupRoot;

@end

NS_ASSUME_NONNULL_END
