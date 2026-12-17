// SPDX-License-Identifier: GPL-3.0-only
//
//  WCHotd0g.h
//  hotd0g 通道：让 siriactionsd 解析我们伪造的 FileProvider 书签，拿它发出来的
//  sandbox extension。不需要 App Group，能到 /private/var/mobile/Containers
//  ——微信 / QQ 的数据容器就在里面。
//
//  移植自 WCLab（huami1314/WCLab，GPL-3.0-only）的 WCHotd0g；其实现来自
//  hotd0g（lostfnm/hotd0g，GPL-3.0-or-later）与 blobswap
//  (https://github.com/rooootdev/blobswap, GPL-3.0)，修掉了三个会让它假装成功的问题：
//    1. 伪造的 identifier 必须带空 domain 段：fp:/<blob>/<provider>/<domain>/<item>；
//    2. 载体书签必须是真正的 provider 书签（先引导拿 CloudDocs 的真实 blob）；
//    3. 目标必须真的能打开，不能拿一个"解析到自己容器"的 token 当成功。
//
//  Seal 适配：只保留 Containers 子树的 grant/release（剥掉 Media、Library
//  fid 子路由与日志通知）；失败 method 带可分类关键词——载体缺失含
//  "carrier"，通道被拒含 "hotd0g-unavailable"。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 这条通道能不能到 path（只看静态可达性，不发消息）。
/// Seal 只放行 /private/var/mobile/Containers 子树。
BOOL WCHotd0gCanReach(NSString *path);

/// 为 path 申请扩展。成功返回 handle（用 WCHotd0gRelease 释放），失败返回负数。
/// method 输出结果说明 / 失败原因（含分类关键词），用于诊断。
int64_t WCHotd0gGrant(NSString *path, NSString *_Nullable *_Nullable method);

/// 释放 WCHotd0gGrant 返回的 handle。
void WCHotd0gRelease(int64_t handle);

/// 重置连接与载体缓存（重新授权时用）。
void WCHotd0gReset(void);

/// 清除失败退避。用户主动开关时调用：列表刷新 inspect 失败攒下的退避
/// 不能挡住用户这一次明确操作；inspect/后台刷新不调用，仍受退避保护。
void WCHotd0gClearBackoff(void);

/// 一次性诊断文本：连接、载体、最近一次授权耗时。不主动发消息。
NSString *WCHotd0gDiagnostics(void);

NS_ASSUME_NONNULL_END
