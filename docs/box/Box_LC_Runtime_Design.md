# Box 运行时整合方案：按 LiveContainer 方法运行普通 IPA

日期：2026-12-14。分支：develop/box-runtime。状态：MJ 已批准按 LC 方法推进到能跑。

## 现状结论

- 管理层完整：导入、容器、抽屉 UI、变换器（LCPatchExecSlice 核心已移植）、宿主证书匹配、签名器零件都在。
- 运行层为零：启动按钮终点是 `BoxRuntime.attempt` 抛 `engineUnavailable`。无 dlopen 客、无钩子层、无客 main 调用。
- 此前避开 LC 真方法（进程内 dlopen + 私有钩子）走的替代路线（解释器、ABI 2、ExtensionKit 检查链）已证跑不了普通 IPA。本方案改走 LC 运行时，AGPL-3.0 同许可，上游源码已固定在 `upstream/LiveContainer`。

## 目标形态（与 LC 对齐）

- 客准备：IPA 解包 → 主程序 MH_EXECUTE 转 MH_DYLIB 并注入 TweakLoader 加载命令 → 整包 Mach-O 用宿主同一张证书重签（identifier=Seal bundle ID、无 entitlements、无描述文件）→ 变换后 .app 常驻存放，带失效判定（证书轮换/IPA 更新/TweakLoader 版本）。
- 经典模式：宿主写 selected 键 → 私有 LSApplicationWorkspace 拉起自己 → 旧进程自杀；新进程在 UIKit 初始化前由 bootstrap 读键、做环境伪造（HOME/Bundle/UserDefaults/钥匙串组/AppGroup 模拟/dyld 隐藏）、dlopen 客、跳客 main。
- 多任务模式（第二期）：LiveProcess 扩展（冒充 com.apple.ar.viewer 扩展点）跑客进程，宿主用私有 scene hosting 托管客 scene，dock 切换。
- 钥匙串隔离：宿主 entitlements 预声明 128 个客组，容器随机分一组，SecItem 钩子强制客用自己的组。Seal 自身凭据不用客组。钩子无条件安装：组未被描述文件授权时客钥匙串操作失败，但绝不落入 Seal 的组。

## 分期

### 一期：经典模式进客（地基与多任务共用）

1. 运行时骨架进 Seal 主 App：`Seal/Features/Box/Runtime/` 放 litehook + LCBootstrap 适配版 + Tweaks 钩子集 + LCSharedUtils 适配版。路径适配 Seal 现有 BoxV2 布局，不搬家：
   - 客 .app：`BoxV2/Library/<appUUID>/Guest/<bundleID>.app`
   - 容器 HOME：现有 `Containers/<containerUUID>/`
   - TweakLoader 软链：`BoxV2/Library/<appUUID>/Tweaks/TweakLoader.dylib`（与上游注入路径 `@loader_path/../../Tweaks/TweakLoader.dylib` 对齐）
   - selected 键值改为 appUUID，selectedContainer 为 containerUUID。
2. TweakLoader 独立动态库 target（源码 `Seal/Features/Box/TweakLoader/`，主 App target 排除该目录），产物嵌入 `Seal.app/Frameworks/TweakLoader.dylib`。钩子集照搬上游，含客内 Home 按钮（回 Seal）。
3. 入口改造：自定义 main 分流——有 selected 进客，无则调 Swift 入口 `SealApp.main()`。SealApp 去 `@main`，SwiftUI 生命周期不变。
4. 客签名新路径（LC 模型）：复用 CodeSignKit/SideSign 内核新增"只签 Mach-O"模式；BoxSigning 旧的每客 profile 判据退役。嵌套 appex 主程序同样转换+签名。
5. 启动接线：BoxRuntime 真后端（准备→写键→重开→自杀），加 running 状态；删除应用服务补齐。
6. 宿主 entitlements 加 128 钥匙串组；守卫同步改（R69 target 计数、verify-ipa 白名单、audit 清单）。
7. CI 全绿后出测试 IPA（打包暂停文件在交付时处理，测试版本号走 SEAL_TEST_VERSION 机制），MJ 真机验：导入→启动进客→回 Seal→再进客数据保留。

### 二期：多任务

LiveProcess 扩展 target + scene 托管 + dock/切换/关客；经典模式保留为 per-app 选项。客扩展（LivePlugIn）再后置。

## 已知风险（须真机验证，源码定不了）

- 免费账号描述文件能否覆盖 128 钥匙串组：Seal 自签链与 LC 靠 SideStore 注入不同。若 profile 不授权，客钥匙串不可用（隔离优先），需改签名链在 App ID 上开钥匙串共享并申请相应 profile。
- 经典模式客与 Seal 同进程：文件层面无法完全隔离，属 LC 同款信任模型，MJ 已知情批准。
- 私有 API（LSApplicationWorkspace、scene hosting、dyld 内部结构）随 iOS 版本漂移，上游已适配到 iOS 27，移植时保留版本分支。

## 不做

- 不恢复解释器/ABI 2/ExtensionKit 检查链；BoxSceneHost 壳与 SealBoxRuntime 检查扩展在二期被 LiveProcess 取代时删除。
- 不改 Seal 签名/安装/续签三链路的既有判据；客签名走独立路径，不动 SigningCoordinator。
- main 分支不动；全部工作在 develop/box-runtime。
