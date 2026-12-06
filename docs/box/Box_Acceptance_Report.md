# Box v3.1 验收台账

日期 2026-12-07。基线为 Seal 1.1.1.9，最低 iOS 17.4。

## M0 运行架构与凭据边界

决定将管理层和运行层分开。管理层在 Seal 主程序内完成文件处理与数据操作。运行层需要一个由系统启动、权限可单独配置的目标。当前只启用 Debug 中的 Box 管理入口，待原生运行与宿主凭据保护均得到验证后再评估公开入口。

- Apple 的自定义应用扩展可提供单独进程。iOS 26 的 ExtensionFoundation API 可以作为验证对象，仍需验证签名后能否启动、能否承载 Guest 界面，以及旧系统的替代方案。Seal 的最低部署目标仍为 iOS 17.4。 [Apple 应用扩展文档](https://developer.apple.com/documentation/extensionfoundation/adding-support-for-app-extensions-to-your-app)
- LiveContainer 的公开架构在自身沙盒承载 Guest，引擎及分发模式有独立许可要求。当前这轮只核对了公开架构，未引入其运行源码或第三方依赖。 [LiveContainer 架构](https://livecontainer.github.io/zh-CN/docs/development/architecture) [项目许可证](https://github.com/LiveContainer/LiveContainer/blob/main/LICENSE)
- Apple ID 密钥由 `KeychainVault` 管理，含账户令牌和 P12。导入证书的私钥与描述文件由 `ImportedSigningCertificate` 写入钥匙串。配对由 `PairingStore` 读取 Seal 应用支持目录中的配对文件。签名和 JIT 服务仍留在管理进程。采用同进程执行时，逻辑目录分离无法保护这些资产。 [Apple 代码签名与同进程加载](https://support.apple.com/guide/security-pdf/app-code-signing-process-sec7c917bf14/web)
- 安全验收需用专门签名的测试宿主和测试秘密证明运行目标无法读取宿主钥匙串测试项、配对测试文件、非选中数据容器及导出的日志。当前没有具备预期隔离的运行目标，测试尚未执行。

## 第 1 轮实施与复测

| 项目 | 结果 |
| --- | --- |
| 归档校验 | Box 复用 ZIPFoundation、Seal 路径校验和 Mach-O 读取。遍历条目、限制大小与压缩比、检查重复与目录冲突、校验每个文件完整性。拒绝加密主程序，记录最低系统、架构、依赖和代码签名条目。签名条目的存在不构成签名有效性验证。 |
| 导入和更新 | 单一 actor 管理暂存、哈希、本地应用记录和独立容器目录。应用版本切换先写产物再原子写记录。保留上一份 IPA，可校验后切换回去。当前回滚仅覆盖 IPA，尚无运行后数据快照。 |
| 容器与备份 | 支持新建、切换、重命名、克隆、移除非当前容器。备份包含文件清单及 SHA-256，恢复校验后交换目录。备份排除缓存和临时文件。 |
| 界面入口 | Debug 环境的 Box Tab 可进入管理界面，复用 `SealDrawer` 和本机分享面板。原有容器测试链接仍可访问旧原型。Box 尚未接入源下载、待安装列表及系统分享导入。 |
| 用例修订 | 首次 macOS 宿主测试误用 Mac 系统版本。改为显式注入 iOS 17.4。备份测试随后发现系统临时目录存在路径别名，导致漏备份文件。修正为校验归属后计算规范相对路径，复测通过。 |
| 测试输入 | 自有 UIKit、SwiftUI IPA 已为 iOS arm64 和 17.4 编译，ZIP 校验通过。包含第三方动态框架及 JIT 的运行夹具尚未建立。 |
| 自动化 | macOS 宿主专测通过 4 个用例，覆盖真实测试 IPA 的归档检查、损坏及加密更新失败后的原包保留、回滚保留容器数据、备份恢复和缓存排除。宿主测试复用生产仓储、归档和 Mach-O 检查。依赖 UIKit 的通用 IPA 元数据解析由测试适配层补足。 |
| Debug 编译 | `xcodebuild -project Seal.xcodeproj -target Seal -configuration Debug -sdk iphoneos` 在 SealLiveActivity 的资源编译停止，`actool` 报 CoreSimulator 缺少 iOS runtime。用 iPhoneOS SDK 对启用 Debug 宏的完整应用 Swift 源码执行类型检查，退出码为 0。 |
| 真机与环境 | `xcrun devicectl list devices` 列出 iPhone 14 Pro Max 与 iPhone 16 Pro Max，均显示 unavailable。 |

## 未通过完整验收的项目

| 里程碑 | 状态 |
| --- | --- |
| M0 | 项目基线、主要凭据位置、运行方案和测试条件已记录。真实隔离及拟选运行目标待检验。 |
| M1 | 自有测试包已生成。Guest 原生界面、运行目录重定向、启动退出及回到 Seal 尚未验证。 |
| M2 | Debug 文件导入、搜索、管理抽屉及存储已接入。源与分享入口、图标编辑、最终六行抽屉、动态字体和真机 UI 未完成验收。 |
| M3 | 原生启动、JIT 和 JIT-Less 实际运行、目标进程握手及恢复未完成。 |
| M4 | 存储基本流程在 macOS 专测通过。缓存清理和按版本切换数据已通过宿主专测。真实 Guest 的容器隔离、运行中的数据一致性和系统中断回归待完成。 |
| M5 | 插件运行、兼容选项、Box 专用主屏幕快捷入口和崩溃恢复待完成。 |
| M6 | iOS 17.4、26.x、27.x 的签名与运行组合均未验证。全量回归未执行，Box 未发布。 |

生成自有测试包可在仓库根目录执行 `bash Tools/BoxGuestFixtures/build.sh`。当运行目标具备独立权限并可签名时，使用自有测试包和测试秘密，记录设备、系统、真实前台界面、资源读回、容器 A/B 数据和宿主凭据读取结果。需连续重复启动、退出和恢复过程，方可登记端到端通过。

## Xcode 环境补齐记录

- Intel Mac 的 Xcode 26.3（17C529）首次启动检查通过。iOS 17.4 通用模拟器镜像（21E213，7,229,057,541 字节）已从 Apple 下载，并通过 `hdiutil verify` 完整性校验。镜像保存在 `build/iOS_17.4_Simulator_Runtime.dmg`，可用于后续注册。
- 首次下载在收尾时断开。重试下载完整，Xcode 在注册时报 `SimDiskImageError Code=14`。清理可重建的缓存后，系统盘剩余约 5.2 GiB。使用 `simctl runtime add --move` 再次注册仍报同一空间错误，`simctl list runtimes` 仍为空。CoreSimulator 暂存区已通过 `simctl runtime scan-and-mount` 整理，保留完整的工作区镜像。
- `build/run-box-environment-check.sh` 已完成脚本语法检查。镜像注册后，该脚本创建或使用专用 iPhone 15 Pro 模拟器，启动 iOS 17.4 并运行 `SealTests/BoxLibraryTests`。本轮尚未完成模拟器 Debug 构建及测试。
- 复核时两台已配对 iPhone 均不可用，原生 Guest 启动、JIT、JIT-Less 和宿主凭据隔离仍无真机验收结果。本轮未修改 Seal 应用源码。

## 第 2 轮实施与复测

| 项目 | 结果 |
| --- | --- |
| 导入入口 | Debug 下可从 Box 选 IPA，也可长按待安装应用和下载中心已完成的 IPA 导入。三个入口共用 Box 归档检查和仓储，已下载文件和待安装条目保留。返回 Box 会重读列表。 |
| 图标 | 可选本地图片并恢复原图。新图标缩放为独立 PNG，原 IPA 及其 SHA-256 保持一致。 |
| 数据容器 | 容器页按真实文件大小统计。清理仅处理该容器的 `Library/Caches` 和 `tmp`，拒绝目标目录为越界链接的操作。 |
| 导出 | 分享原 IPA 使用临时硬链接。删除应用或切换版本后，已交给分享面板的文件仍可读取。关闭分享后移除该临时目录。 |
| 自动化 | macOS 宿主共 7 项通过，包含实际测试 IPA 的归档检查，以及新增的自定义图标、缓存清理和导出生命周期测试。宿主测试不覆盖 iPhone 的系统文件选择器和分享面板。 |
| iOS 源码 | 完整 Seal 应用 Swift 源码通过 iPhoneOS SDK、部署目标 iOS 17.4 和 `DEBUG` 的类型检查。资源编译、链接及真机交互仍待验证。 |
| 环境 | 清理了临时解包工具目录，保留其分析项目及模拟器镜像。当前系统盘约 5 GiB 可用，模拟器尚未注册，未交付 IPA。 |

尚待完成的项目包括通过实际隔离验证的 Guest 运行目标、JIT／JIT-Less、运行时插件、主屏幕启动、Guest 运行后的数据快照真机验证，以及各签名类型和系统版本的真机验收。

## 第 3 轮版本回滚验收

- 导入更新时保留旧版本的容器目录，并为新版本复制一份起始数据。等新 IPA 和容器目录都写好后，再原子提交版本和容器指向。切换版本时同步恢复容器清单、名称和选中项，来回切换保留各自数据。
- 旧记录缺少快照时沿用现有容器，切换前给出说明。保留版本的容器目录缺失时，本次切换失败，使用中的版本和容器保持可用。
- macOS 宿主专项共 9 项通过，Seal Debug 源码通过 iPhoneOS SDK 类型检查。本轮验证覆盖版本间双向切换、旧记录兼容和快照缺失后的状态保留。未运行 Guest、未执行 iOS 真机验证。

## 原生插件测试包

自有 UIKit 测试 IPA 增加预置的 `BoxFixturePlugin.framework`。用户点「测试内置原生插件」后，测试应用请求系统加载该 Framework，调用固定入口并显示返回值校验结果。测试应用只有自身资源和沙盒测试数据。通过 iOS arm64 编译、最低系统版本和 ZIP 校验。同一 C 插件入口在 macOS 上实际调用成功。

Seal 现有 JIT 服务可以接收有效 Bundle ID 或 PID，Box 目前没有能产生并验证这两项身份的独立 Guest 运行进程。这次测试包用于验证已签名预置 Framework 的无 JIT 路径。Box 内启动外部 IPA、独立进程、JIT 与运行时载入用户导入的插件均尚未实现。当前两台真机不可用，未验证测试包在 iOS 上的加载结果。

## M1 独立运行进程验证

`Tools/BoxRuntimeProbe` 是独立的 ExtensionFoundation / ExtensionKit 测试工程。宿主用应用内扩展点发现内置扩展并显示其原生界面。宿主和扩展显示各自 PID，扩展写入并读回自身测试文件。退出通过关闭宿主呈现的扩展界面验证。工程不含 Seal 的凭据或共享权限。

本机以 iOS 26.2 SDK 完成无签名的真机目标编译和链接。两份可执行文件、扩展点注册文件、Bundle 标识及版本均核对通过。两台已配对 iPhone 均离线，实际扩展启动、独立 PID、数据读写和返回尚未测得。此验证只覆盖独立运行目标的前置条件，导入 IPA 后显示其 Guest 界面的 M1 验收仍未完成。复现见 `Tools/BoxRuntimeProbe/README.md`。

## Linux 源码审计与瘦身轮次（2026-12-07）

- 新增 IPA 完整归档展开准备，复用归档路径及 Mach-O 校验；失败清理暂存，保留原 IPA。导出从硬链接改为独立副本并进行哈希校验。
- `bash Tools/BoxHostChecks/run.sh` 在 Linux Swift 6.2 上完成 11 项归档专项检查，覆盖完整资源和空目录、原包不变、路径穿越、重复路径、大小写冲突、文件目录冲突、多 app、加密、系统版本、Mach-O 类型及资源损坏。该测试不执行 Guest，也不覆盖全部 Box 仓储或 UI。
- 对 471 个 Swift 源文件进行私有符号静态筛查，移除 16 个经引用核对的私有符号，涉及 11 个文件，减少 191 行（含注释及空行）；保留刻意设置的预览和回退代码。15 个修改过的 Swift 文件语法解析通过。无法替代完整 Xcode 类型检查、链接及回归测试。
- 原始与修改版的静态回归守卫均因缺少 `reconcileInstalledAppsWithDevice(userInitiated:)` 的旧签名标记而报错。属于基线已有问题，不能登记为通过。本轮未擅自放宽守卫。
- 对 4 个 PNG 文件仅重压缩 IDAT 数据，原始尺寸、像素、颜色信息及其他 PNG chunk 完全一致，共减少 408346 字节。保留 Live Activity 图标备用链路。未构建新的 Assets.car 或 IPA，实际发布体积变化未测量。
- Box 仍为 Debug 管理模块，未启用未经验证的运行能力。真正的 Guest 加载、JIT/JIT-Less、运行时插件和独立安全边界均未完成；没有 Xcode/iOS 真机环境可验证。不可宣称完整 Box 已交付。

## 第 4 轮：运行准备依赖核查与独立进程隔离夹具

- 在完整解包准备后，只读核查主应用内的 dylib 和 Framework 主程序（按 CFBundleExecutable 或标准名称定位）。复用既有 IPAPluginMachO 解析器，检查 iOS 平台、ARM64 兼容性、加密状态、最低系统及签名条目存在性；保守检查所有候选动态库，排除独立扩展、Watch 与 App Clip 子包。新增 `SEAL-BOX-014` 并重新生成错误码清单。未修改 Guest 原程序或验证 dyld 链接、签名有效性及运行授权。
- `BoxLibrary.validateRuntimePreparation` 返回实际依赖检查结果，UI 显示真实检查数量，原有记录格式不变，失败清理临时解包目录。该功能不是启动按钮。
- Linux Swift 6.2 专项测试连续 3 轮，每轮 17/17 通过（共 51 次检查）；新增 framework/dylib 清单、损坏 dylib、模拟器 dylib、更高最低系统、加密 dylib、缺失 framework 主程序用例。用例是合成 Mach-O 归档，不执行 Guest。原 `SealTests/Box/BoxLibraryTests` 调整了返回类型断言，尚未用 Xcode 执行。
- 独立 `Tools/BoxRuntimeProbe` 增加合成宿主文件/钥匙串测试项、宿主读回、扩展自身钥匙串正向对照和宿主测试项读取限制验证。只用合成数据，不带 Seal 真实凭据。新增代码语法解析通过；未用 iOS SDK 类型检查或在真机执行，不能登记为隔离通过。
- `swiftc -frontend -parse` 对本轮变更的 6 个 Swift 文件通过。没有 Xcode/iPhone，故无法进行应用全量编译、链接、签名、真机运行和完整回归。基线静态守卫此前失败，未修改其约束。
- 核心 M1/M3 仍阻塞：当前工程无经验证的可部署 Guest 加载目标。既不能以预编译扩展冒充导入 IPA，也不能在持有真实签名、账户和配对凭据的管理进程中直接加载不可信程序。需在授权 Mac/iPhone 环境确定可部署且具备实际隔离的运行架构，并验证自有 UIKit、SwiftUI、Framework、JIT 测试 IPA。JIT/JIT-Less、真实多开、运行时插件、崩溃恢复未通过验收。Box 发布门保持关闭。

结论：本轮交付的是经 Linux 专项测试的运行准备改进及未真机验证的隔离夹具，不是完整运行引擎。V3.1 的全部实现条件未满足。

## 第 5 轮：插件文件管理（并非 Guest Runtime）

- 在 BoxLibrary actor 中增加按 Guest 独立的插件仓储。真实复制 dylib 到 UUID 文件、原子提交 JSON、检查格式与系统版本、SHA-256 去重，默认停用，启用偏好写入前重新核对文件大小、哈希与格式；移除和孤儿文件清理。插件为应用级偏好，更新/回滚 IPA 时保留；不声称任何版本的实际 ABI 或签名兼容性。单文件暂定 128 MiB、每 Guest 最多 64 个，属于本轮管理限制。
- 沿用 SealDrawer，在应用操作列表增加「插件」，二级抽屉支持导入、保存启用偏好和删除。使用单一文件选择器处理图标、备份和 dylib。明确显示运行引擎未接入，不执行插件，不创建虚假启动按钮。新增源码已登记到现有 Xcode 工程，XcodeGen 仍按 Seal 目录收集。
- Linux Swift 6.2 专项连续三轮，每轮 17 项归档检查 + 9 项插件仓储检查均通过（78 次）。归档与插件仓储使用实际生产代码；SHA-256 在 Linux 宿主测试用系统 sha256sum 适配，iOS 生产复用 AppFileStore.streamingSHA256。插件夹具为合成 Mach-O，不执行原生代码。4 个变更 Swift 文件语法解析通过，未完成 Xcode 类型检查、签名、真机 UI 或全量回归。
- 架构复核：LiveContainer 公开说明其 Guest 数据不具备相互独立的系统沙盒；其 LiveProcess 加载架构不是把普通 `.app` 放到 ExtensionKit 就能复现。Seal 管理进程持有签名私钥、账号和配对凭据，因此不能将未经隔离验证的任意 Guest 直接装载到管理进程后宣称满足 V3.1。当前工具环境无 Xcode、iPhone 真机或可用的独立 Guest 加载目标。现有预编译扩展夹具不构成 Guest Loader。原生运行、实际 JIT/JIT-Less、插件执行、运行中的数据隔离、生命周期与正式发布仍未实现/验收。参考 https://livecontainer.github.io/zh-CN/docs/development/architecture 和 https://support.apple.com/guide/security-pdf/app-code-signing-process-sec7c917bf14/web 。

## 第 6 轮：LiveContainer 源码基线与核心运行测试夹具

- 用户提供的原始源码 ZIP 对应 commit `5e25b29094b47cce3112de078d5cf63ac363bb8d`。完整保存 251 个文件至只读参考目录 `upstream/LiveContainer`，保留原始许可证。未修改上游代码。ZIP 缺 `litehook/src/litehook.h` 和 `litehook/src/litehook.c`，无法直接构建其真实加载器；当前网络 GitHub DNS 解析失败，不能获取固定版本子模块。提供固定 commit 递归获取、完整性校验及独立 Xcode 构建工具，尚未运行 Mac 构建。
- 新增自有 C 测试夹具、UIKit 测试按钮及独立外部 dylib 构建步骤。测试插件构造函数仅设置当前进程的合成标记；动态代码测试仅尝试通过常规内存权限 API 执行一个返回 42 的自有函数，拒绝时报告错误，不绕过系统权限。
- Linux 4 项源码基线测试通过（包含明确拒绝缺失依赖和篡改文件），实际本地插件加载与动态函数连续三轮通过（每轮三项）。Swift 语法检查及 shell 语法检查通过。未执行 iOS 代码编译、签名或真机测试；不是四项生产运行功能的验收结果。
- 生产 Box 源码未引入 LiveContainer 的运行期 Hook、共享凭据或私有运行目标；仍保留 V3.1 安全发布门。Guest Loader、JIT、JIT-Less 和实际 dylib 加载在 Seal 内均未完成。本轮新增的测试工具和参考源码用于验证下一阶段的独立运行目标，不能用它们代替 Seal 内原生运行。见 `Tools/BoxRuntimeLab/README.md`。

## 第 7 轮：补齐用户上传的两个上游子模块

- 将 litehook `a7e9f599d7f0b3d77008ad62bf10cb10dab6eca9` 和 fishhook `c9e910db5a56dafc7e8e05798dfcb783f5329567` 分别补入 `.gitmodules` 声明路径，保留原始许可证。18 个文件（排除 `.DS_Store`）与 ZIP 内容一致；原有 251 个上游文件哈希不变。依赖版本来自 ZIP 注释，尚未核实父提交锁定的 gitlink，不能视为正式递归检出。
- `runtime_lab.py check` 增加依赖哈希及额外文件检测。独立参考构建新增显式 `--archive-snapshot` 路径，默认严格递归检出模式不放宽。锁定的 Swift Package 仍需 Xcode 解析。三个轮次各 7 项源码校验通过，另有三轮 Linux 夹具实际运行通过。实验构建调用因当前 Linux 无 Xcode 返回 3，未执行 iOS 编译。日志见 `Linux_Runtime_Dependencies.log`。
- 本轮只解决源码缺件与参考构建准备，不修改 Seal 生产运行目标。Guest Loader、JIT、JIT-Less、dylib 实际加载均未完成 Seal 集成或真机验收；宿主凭据隔离仍为发布门槛。
