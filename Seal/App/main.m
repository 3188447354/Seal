// Seal 进程入口：Box 经典模式的宿主/客分流点。
//
// 为什么分流必须在 UIKit/SwiftUI 初始化之前：
// 经典模式下同一个进程要么是 Seal 本体、要么是客应用，二选一且不可逆。
// 进客要先伪造 Bundle/HOME/UserDefaults/钥匙串组等进程身份，再 dlopen 客
// 并跳客的 main；这些伪造一旦等 SwiftUI 生命周期启动（SealApp.init 已建
// 容器、跑钥匙串迁移、scene 已创建）就全晚了——宿主身份已经固化、宿主的
// 副作用也已经在客进程里跑过一遍，改不回来。所以入口从 SwiftUI 的 @main
// 挪到这里：先由 BoxBootstrapMain 读启动选择（box.selectedAppID 等键），
// 决定进客还是回宿主；只有回宿主时才调 Swift 入口 SealSwiftMain，
// SealApp 的生命周期与原来完全一致。
#import "BoxRuntimeBootstrap.h"
#import <Foundation/Foundation.h>

// SealApp.swift 里 @_cdecl("SealSwiftMain") 导出的 Swift 入口，
// 内部调 SealApp.main()。用 C 符号跨语言对接，避免 main.m 依赖 Swift 头文件。
extern int SealSwiftMain(int argc, char *argv[]);

// 经典启动选择只在新鲜时有效：宿主 Swift 侧（BoxRuntime）在请求
// relaunch 前写 box.hostLaunchRequestedAt 时间戳，新进程在窗口内消费它。
// relaunch 两次失败后进程 exit，选择键会残留；若不设过期，用户下次点
// Seal 会被直接送进上次失败的客，而不是 Seal 界面。过期/无时间戳的
// 客选择在这里清掉并写 box.error，直接回宿主 UI。
static BOOL BoxConsumeFreshLaunchSelection(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *selected = [defaults stringForKey:@"box.selectedAppID"];
    if (!selected.length || [selected isEqualToString:@"ui"]) {
        [defaults removeObjectForKey:@"box.hostLaunchRequestedAt"];
        return YES;
    }
    NSTimeInterval requestedAt = [defaults doubleForKey:@"box.hostLaunchRequestedAt"];
    NSTimeInterval age = NSDate.date.timeIntervalSince1970 - requestedAt;
    [defaults removeObjectForKey:@"box.hostLaunchRequestedAt"];
    if (requestedAt > 0 && age >= -300 && age <= 90) {
        [defaults synchronize];
        return YES;
    }
    [defaults removeObjectForKey:@"box.selectedAppID"];
    [defaults removeObjectForKey:@"box.selectedContainerID"];
    [defaults removeObjectForKey:@"box.launchURL"];
    [defaults removeObjectForKey:@"boxGuestAppId"];
    NSString *stamp = [[NSISO8601DateFormatter new] stringFromDate:NSDate.date];
    [defaults setObject:[NSString stringWithFormat:
        @"[%@ @ %@] 上次客应用启动请求未能完成，已回到 Seal。请重新启动该应用。",
        selected ?: @"unknown-app", stamp]
                 forKey:@"box.error"];
    [defaults setObject:selected ?: @"" forKey:@"box.errorAppID"];
    [defaults setObject:stamp forKey:@"box.errorAt"];
    [defaults synchronize];
    return NO;
}

int main(int argc, char *argv[]) {
    if (!BoxConsumeFreshLaunchSelection()) {
        return SealSwiftMain(argc, argv);
    }
    int result = BoxBootstrapMain(argc, argv);
    if (result == BOX_BOOTSTRAP_RUN_HOST) {
        return SealSwiftMain(argc, argv);
    }
    // 进客成功时 BoxBootstrapMain 永不返回（客 main 接管进程）；
    // 能走到这里说明进客失败，错误已写进 box.error 供宿主 UI 消费，
    // 原样返回其退出码，不再启动宿主 UI 掩盖失败。
    return result;
}
