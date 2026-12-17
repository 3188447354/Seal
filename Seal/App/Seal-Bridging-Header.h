// Seal 主 App 的 Swift/ObjC 桥接头。
//
// 只暴露 Box 运行时给宿主 Swift 侧的两个入口：启动客应用
// （BoxLaunchGuestApp）与消费上次进客失败留下的错误
// （BoxConsumeLaunchError）。进程分流的 BoxBootstrapMain 只给 main.m 用、
// 回宿主的 BoxReturnToHost 只给客内 TweakLoader 用 dlsym 找，都不经 Swift，
// 但声明同在一个头里，Swift 侧看见也无害——不另拆头文件制造第二份声明。
#import "BoxRuntimeBootstrap.h"
#import "BoxGuestSceneViewController.h"
#import "SealGlassCore.h"
