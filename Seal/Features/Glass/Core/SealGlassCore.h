// SPDX-License-Identifier: GPL-3.0-only
//
//  SealGlassCore.h
//  Seal 液态玻璃核心层对 Swift 的唯一桥接头。
//
//  本目录代码移植自以下 GPL 项目（各文件头注明具体来源）：
//    - WCLab（huami1314/WCLab，GPL-3.0-only）：hotd0g 通道、微信容器列举、
//      mmexpt 定位、实验缓存引擎（WCLabExptEngine / ExptStore / WCSandbox /
//      WCLSParser / WCLSDatabase）；
//    - hotd0g（lostfnm/hotd0g，GPL-3.0-or-later）：通道原始实现；
//    - GlassForSlabs（VincentGan260/GlassForSlabs，GPL-3.0）：QQ 配置读写
//      （ZBQQStore）与按 Bundle ID 定位容器的路径（ZBBackend 子集）。
//
//  只认微信 / QQ：本接口不提供通用文件浏览或任意路径读写；内部沙盒扩展
//  只申请这两个应用的数据容器。所有方法可从任意队列调用（内部串行化），
//  但 grant / 定位可能耗时数秒，不要在主线程调用。
//
//  diagnostic 关键词（Swift 侧靠它分类失败，成功时为 "ok"）：
//    "carrier"              载体书签缺失（iCloud Drive 未就绪等）
//    "application-identifier" 本 App 签名形态不支持（标识缺失/通配/不匹配）
//    "hotd0g-unavailable"   通道不可用（系统已修复或守护进程拒绝）
//    "mmexpt-not-found"     微信未登录或找不到实验缓存
//    "qq-account-not-found" QQ 账号配置找不到（未安装/未登录）
//    "target-running"       目标应用运行中，需先完全退出
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SealGlassResult : NSObject
@property (nonatomic) BOOL ok;
@property (nonatomic, copy) NSString *message;
@property (nonatomic, copy) NSString *diagnostic;
/// inspect 时的当前状态；未知时为 nil。
@property (nonatomic, copy, nullable) NSNumber *enabled;
@end

@interface SealGlassCore : NSObject

/// 所有已安装微信（含多开分身）。每项含 bundleID / displayName / containerPath。
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)weChatApps;

/// 按 Bundle ID 定位数据容器（QQ 多开 mapped ID 用这个；微信也可）。
/// 失败返回 nil，diagnostic 含可分类关键词。
+ (nullable NSString *)containerPathForBundleID:(NSString *)bundleID
                                     diagnostic:(NSString *_Nullable *_Nullable)diagnostic;

/// 进程是否在运行（进程名如 @"WeChat" / @"QQ"）。
+ (BOOL)isProcessRunning:(NSString *)processName;

/// 设备上实际安装的该 Bundle ID 应用版本（App Store 版版本门槛用）。
/// 问不到返回 nil，调用方按未知处理，不假装判过。
+ (nullable NSString *)appVersionForBundleID:(NSString *)bundleID;

/// 只读检查指定微信容器的液态玻璃开关状态。
+ (SealGlassResult *)inspectWeChatContainer:(NSString *)containerPath;

/// 开/关指定微信容器的液态玻璃。开启写入前保存原始状态快照并锁定缓存；
/// 关闭还原原始状态（原本不存在则删除该键）并解锁。微信运行中拒绝执行。
+ (SealGlassResult *)setWeChatGlassEnabled:(BOOL)enabled containerPath:(NSString *)containerPath;

/// 只读检查指定 Bundle ID 的 QQ（含多开 mapped ID）液态玻璃状态。
+ (SealGlassResult *)inspectQQBundleID:(NSString *)bundleID;

/// 开/关指定 Bundle ID 的 QQ 液态玻璃：偏好键为主开关，旧版 MMKV
/// UnitedConfig 键双写；首次修改前按账号备份原始状态（只备不覆盖），
/// 开启写开、关闭写显式关（不删偏好键，保证账号可被反复发现）。
/// QQ 运行中拒绝执行。
+ (SealGlassResult *)setQQGlassEnabled:(BOOL)enabled bundleID:(NSString *)bundleID;

/// 一次性诊断文本（不主动申请扩展）：签名标识、通道状态、目标进程状态。
+ (NSString *)diagnostics;

@end

NS_ASSUME_NONNULL_END
