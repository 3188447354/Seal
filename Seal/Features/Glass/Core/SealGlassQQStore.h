// SPDX-License-Identifier: GPL-3.0
//
//  SealGlassQQStore.h
//  QQ 液态玻璃配置读写（内部接口，Swift 只经 SealGlassCore 调用）。
//  移植自 GlassForSlabs（VincentGan260/GlassForSlabs，GPL-3.0）的 ZBQQStore，
//  参数化 Bundle ID 以支持多开 QQ 的 mapped ID。
//

#import <Foundation/Foundation.h>
#import "SealGlassCore.h"

NS_ASSUME_NONNULL_BEGIN

@interface SealGlassQQStore : NSObject

/// 只读检查指定 Bundle ID 的 QQ 液态玻璃状态（全部已登录账号）。
+ (SealGlassResult *)inspectBundleID:(NSString *)bundleID;

/// 开/关指定 Bundle ID 的 QQ 液态玻璃。调用方须已确认 QQ 未运行。
+ (SealGlassResult *)setEnabled:(BOOL)enabled bundleID:(NSString *)bundleID;

@end

NS_ASSUME_NONNULL_END
