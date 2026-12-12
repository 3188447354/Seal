# Box 当前交付状态（未完成）

## 2026-12-10：全新 Box V2 当前状态（以下旧实现记录仅供历史查阅）

2026-12-12：对照固定上游 LCBootstrap.m 的 dirList，默认容器实际初始化增加 Library/Cookies 与 SystemData，保留现有目录、数据和文件保护策略，不迁移或删除数据。新增重复初始化保留数据与拒绝符号链接测试，尚未执行 Apple SDK 编译。仅为原生环境目录布局对齐，不改变进程 HOME、系统 Bundle 身份、系统沙盒或 Guest 加载行为；CI/IPA 打包暂停。

2026-12-12：完善现有授权重签交付校验，记录 Seal 主程序实际签名的钥匙串访问组（包括默认 App ID），签后读取 Guest 实际访问组，拒绝共享宿主访问组、通配符或未知宿主访问身份，不把 profile 授权模板视为实际访问组。新增 XCTest，未运行 Apple SDK 编译或真机测试。仅为签名链凭据隔离保障，不代表运行时隔离或 Guest 启动完成。CI/打包暂停。

2026-12-11：修复现有 BoxSceneHost 生命周期：已认证远程 XPC 断开或失效时同步清除 EXHostViewController configuration、释放连接，终止当前 mount；防止终止后的迟到激活回调或重复断开报告恢复该界面。保留原有身份/PID 验证，不启用普通 Guest 执行、未接入生产远程 Scene。Apple SDK 编译与真机生命周期测试待验证，CI/打包继续暂停。

2026-12-11：收紧已有授权重签的身份校验：从选定描述文件解析唯一完整 App ID（保留合法旧账号 App ID 前缀），拒绝畸形或不匹配的授权标识，签后同时核对 profile 标识和完整已签名 App ID，不再只匹配 Bundle ID 后缀。新增正反例 XCTest，尚未执行 Apple SDK 编译。此为现有签名链修复，不实现 Guest 加载、入口执行或 Scene；CI/打包继续暂停。

增量：实际复用上游 LCPatchExecSlice 的主程序类型、标志、PAGEZERO 转换及 LC_ID_DYLIB 两个辅助方法，接入已有授权 profile 的临时 Guest 副本重签链。仅支持满足原始布局与空间条件的未加密 ARM64/ARM64e；不注入插件、不采用上游验证绕过，转换后继续由现有签名器及系统校验，扩展识别转换后的主映像和原 LC_MAIN。原始 IPA 与数据不改动。未编译及真机验证；尚未调用 Guest 入口，未完成 LCBootstrap 和原生 UI。CI/打包暂停。

增量：直接复用 LiveContainer LCMachOUtils.m 的 checkCodeSignature 中 F_ADDFILESIGS_RETURN / F_CHECK_LV 系统签名验证调用，接到已授权的 SideSign 重签后及扩展端实际接收文件。沿用已有解析器校验 LC_CODE_SIGNATURE 范围，不修改系统验证策略；无签名、拒绝或平台不支持均停止交付。新增无签名拒绝测试，未运行 iOS 编译或真机验证；并未实现原生 Guest 加载，也不等同完整上游 JIT-Less。CI/打包暂停。

增量：暂停新建/克隆/备份等外围开发。默认运行链路接入既有 SideSignAppSigner 的真实标准重签调用：本机同宿主证书私钥、已有目标 Bundle ID 和设备授权 profile、临时工作区、签后资源与身份校验、重新归档、只读 XPC 传输及清理。未申请 App ID、未修改主程序类型或系统校验、未传出私钥。当前保守拒绝嵌套 app/appex/xpc，无目标授权 profile 时明确失败；并非 LiveContainer 无需每 Guest profile 的 JIT-less 转换链，仍不运行普通 IPA。仅试验性独立扩展启动路径调用，单元测试新增 profile 匹配，尚未编译/真机测试。CI 和打包继续暂停。

增量：复用上游 LCContainer.swift 的 makeLCContainerInfoPlist 字段构造，新增 BoxLCContainerMetadata；沿用 Seal 原有 UUID/JSON 索引和目录，默认容器及新建、改名、克隆、备份恢复同步派生 LCContainerInfo.plist。克隆和 ZIP 不继承旧元数据，keychainGroupId 固定 -1（未授权），不启用 App Group 或 IDFV 模拟。保留上游版权和 AGPL-3.0，尚未接入运行时 hooks，新增单测待验证；CI 与打包暂缓。

增量：实际提取并复用固定上游 LCAppInfo.m 四个 Objective-C 元数据方法（urlSchemes、displayName、version、bundleIdentifier），通过 SealLCMetadata 模块接入宿主和试验性独立扩展的 Info.plist 读取。保留原方法名，Seal 仅命名适配模块及外部产品身份；保留原版权及 AGPL-3.0。没有引入系统验证绕过或加载代码。仅元数据部分，不等同于完整 LCAppInfo，待编译；CI/打包暂缓。

用户明确目标为 LiveContainer 普通 IPA 兼容，不要求第三方 Guest 改源码、增加 Seal 自定义 ABI 或专用组件入口。保持现有 Seal UI，继续以仓库固定 upstream/LiveContainer/README.md、LCAppModel.swift、LCAppInfo.m、LCBootstrap.m、LiveProcess/main.m 为参考。上游包含私有 dyld/NSBundle/XPC 修改及验证绕过，不能直接等同于公开系统授权路径；不复制验证绕过，不将凭据送入 Guest。此次对齐上游 JIT-less 同证书前置条件：读取宿主实际签名证书序列号和 DER SHA-256，匹配 Seal 本地导入证书及账号历史 P12，检查证书有效期及私钥存在，仅返回匹配状态，不自动创建、撤销或导出证书，不执行 Guest 重签。未编译验证；通用 IPA 执行仍未实现，保持 CI/打包暂停。

增量（暂缓 CI）：新增只读 Guest 依赖图，MH_DYLIB / LC_ID_DYLIB 检查、递归包内映像扫描、@loader_path/@executable_path/@rpath 和继承 runpath、按架构匹配、强弱缺失依赖及系统库引用分项统计，限制遍历和路径范围。实际扩展检查回报依赖摘要，宿主不将系统库引用分类当作 dyld 解析成功。该图为保守静态诊断，不执行任何 Guest，不替代系统 dyld，也未验证完整 dyld 语义。新增测试尚待统一编译。未修改发布门或打包配置。

增量（暂缓 CI）：扩展端新增独立只读 BoxGuestImageInspector，检查 ARM64/ARM64e、fat 范围、LC_MAIN、可执行段、平台/最低版本、加密标记及依赖/runpath；将实际检查架构与宿主预检比对。不映射可执行内存、不调用入口，不执行普通 IPA；对未含明确 LC_MAIN/平台命令的旧格式暂不支持。修复归档全局条目上限、覆盖防护及断连时复制/解包取消检查。新增入口/加密/损坏范围测试，待统一 CI。生产安全门未修改。

增量（暂缓 CI 的开发批次）：上一独立扩展 run 48500975691 已通过。新增 BoxGuestArchiveManifest、只读文件句柄 XPC、与当前容器绑定的真实原始 IPA 来源、扩展私有目录中的流式 SHA-256 校验和有限 ZIP 解包、请求关联/清理及状态回报；扩展不接受宿主路径、私钥、任意命令，拒绝符号链接、目录穿越和超限归档。新单元测试覆盖原始 IPA 保留、哈希及 Bundle ID 不匹配拒绝、临时目录释放。代码未编译验证，尚无真实 XPC 真机测试；不执行 Guest、未实现 JIT-Less 或远程 Scene。依用户要求开发提交暂缓 CI，不修改发布安全门。

本轮 CI 修复：ba7d098 的独立扩展构建 run 48492146983/job 148965385057 实际 Xcode BUILD SUCCEEDED，日志确认 SealBoxRuntime.appex 已复制到 Seal.app/Extensions，且存在可执行文件并通过 CFBundleIdentifier 校验。最终 find 校验误使用 *.appext，导致退出码 1；将两处后缀恢复为 *.appex，保留原有目录、可执行文件、Bundle ID 及 plist 检查。Linux 本地执行对应文件检查片段的 bash -n 和四种文件系统夹具：Extensions 正常、PlugIns 正常、错误后缀拒绝、缺可执行文件拒绝，全部符合预期；不是 Apple SDK 或真机测试。标准 run 48492146872 的 compile-gate、signer-tests 通过，Swift/UI 回归与发布安全检查仍失败（保留检查，不改动）。独立扩展重新编译待新 CI；普通 IPA 实际加载和 JIT-Less、进程握手及 Scene 真机验收仍未完成。继续保持打包暂停。

增量：新增独立 SealBoxRuntime ExtensionKit 构建目标、共享版本化 XPC 协议及扩展端真实应答（独立进程 PID）；宿主 opt-in 构建时通过系统 Monitor 发现嵌入扩展、连接并发起握手，完成后释放连接。仅 project-box-runtime.yml 选择性构建，专用 CI 编译并检查嵌入身份，不产出 IPA、不改变默认 project.yml 或发布安全门。扩展不带 Seal 账号、签名材料、共享组或 Guest 加载代码，始终以真实 guestStarted=false 应答；仍需签名安装验证进程握手。当前绑定固定 canonical com.mjorb.seal，重写宿主 Bundle ID 的 ID 签适配尚未完成。普通 IPA 原生加载、JIT-Less 重签、实际远程 Guest Scene 仍未完成。上一提交 f2eb69a 的 Release、签名器及 Box 21 个专项单测通过，全局回归仍有 37 个 Swift issues / 21 个 UI failures，发布安全检查仍失败。

增量 BoxSceneHost：通过公开 ExtensionKit EXHostViewController 承载专用已安装扩展提供的远程 Scene，绑定独立进程请求 UUID、应用及容器 UUID 与 XPC PID，拒绝尚未实际启动的 Guest；处理激活、断开、退出清理。此宿主适配尚无扩展端实现与生产展示入口，未验证普通 IPA 界面、触摸、键盘、窗口或 UIApplication 生命周期。同步修复 run 48483065967 的 Swift actor 检查错误（BoxLiveProcess 配置非 Sendable，改用同 actor 同步初始化入口）；最新编译与测试待验证。不修改签名、权限和生产发布门。

增量 BoxLiveProcess：新增版本化进程请求/应答、请求 UUID/容器 UUID/经 XPC 认证的独立 PID 校验、iOS 26+ ExtensionFoundation 宿主连接适配（系统 AppExtensionProcess、XPC、超时、取消和断开清理）。尚未声明或嵌入 SealBoxRuntime.appex，尚未接入扩展端实现、Guest 代码执行或远程 Scene；生产启动仍明确阻塞。iOS 17.4–25 不调用该 API，原部署目标和签名/发布配置不变。新增协议测试待 CI。参考 Apple ExtensionFoundation 文档，不恢复旧 Box 代码。

增量：BoxContainerStore 新增独立原子容器索引，兼容当前 BoxV2 默认目录，实际支持创建、选择、改名、克隆、缓存清理、删除（至少保留一个）及 ZIP 备份导出/恢复为新容器。容器目录与选中项接入启动准备；UI 调用异步存储服务、显示实际容量及选中项。拒绝符号链接和不安全的归档路径，保留原 IPA、既有容器和凭据目录。备份只含所选容器数据但可能含敏感应用数据，分享前提示。新增持久化、克隆、备份恢复测试，尚未取得 CI 通过证据；仍非系统级沙盒。

增量：BoxRuntime 统一持有启动会话，管理准备、阻塞、取消和失败状态；首页接入可取消启动准备。尚未连接受系统授权的原生执行后端，未实现 Guest 实际启动、退出运行进程或原生 UIApplication 生命周期。没有将预检结果当作运行成功。新单测覆盖准备成功仍阻塞、取消与失败后重试，待 CI 验证。

旧 Box 代码已在 7831d9a 清除。当前生产入口为 BoxLibraryHomeView，BoxImportLibrary 持久化原始 IPA；BoxGuestPrepare 复用流式安全解包和只读可执行文件检查；BoxSigning 仅检查 Seal 已安装签名身份、描述文件及有效期，尚非 Guest 签名器。本次新增 BoxBootstrap，统一准备流程及互斥检查，按已导入应用的默认容器初始化 Documents、Library/Preferences、Library/Application Support、Library/Caches、tmp，不修改进程全局环境，保留既有数据。界面明确显示尚未启动。当前没有普通 IPA 的原生运行器、独立 Guest 进程、远程 Scene 或真正的系统级隔离。插件暂缓，生产发布门不变。以上新代码待云端编译与测试；以下历史章节不得用作当前实现证据。


本目录为累计源码快照，不是完成版或可发布 IPA。此前已交付的归档、导入、数据管理、插件文件管理、代码清理及资源优化均保留。LiveContainer 及两个子模块位于 `upstream/LiveContainer`，未接入生产启动目标。

## 当前阻塞

- `Seal/Features/Box/BoxLibraryView.swift` 仍位于 `#if DEBUG`，运行设置只执行准备检查，没有真实 Guest 启动入口。
- `upstream/LiveContainer/LiveProcess/main.m` 使用上游独立扩展入口和进程级运行机制；其 `Info.plist`、`LiveProcess.entitlements` 与 Seal 的生产权限配置不同。不能直接复制其配置并认为隔离成立。
- `Tools/BoxRuntimeProbe` 是预编译独立扩展测试，不是动态 IPA 加载器。
- 当前执行环境 Linux，无 Xcode/iPhoneOS SDK、签名安装和未越狱真机。无生产运行成功证据；精确子模块 gitlink 尚未核实。

## 四项核心验收

| 项目 | Seal 生产状态 |
|---|---|
| Guest Loader | 未完成 |
| JIT 原生运行 | 未完成 |
| JIT-Less 原生运行 | 未完成 |
| dylib 实际运行时加载 | 未完成 |

不得通过编译、参考源码存在、Linux 测试夹具通过或 UI 状态替代上述验收。安全发布门保持关闭。不应为获得启动成功而向 Guest 开放 Seal 的账户、签名私钥或配对文件。

## 本次快照校验

重新运行 `python3 Tools/BoxRuntimeLab/runtime_lab.py check`、`python3 Tools/BoxRuntimeLab/test_source.py`（7 项通过）、`bash Tools/BoxRuntimeLab/test_host.sh`（3 轮宿主夹具通过）。仅验证归档完整性和宿主测试行为，不验证 iOS。

详见 `Box_Acceptance_Report.md` 与 `Tools/BoxRuntimeLab/README.md`。本次合并交付未新增生产运行引擎代码。

## 2026-12-07：加载准备增量

新增逐 Mach-O、逐架构的强/弱依赖、LC_RPATH、入口与 fixup 类型清单，供后续 Loader 设计和诊断使用；不表示已完成 dyld 符号解析。主程序、内置库和插件统一拒绝加密或格式不足的加密命令。扩展与独立模块测试边界保持不变。新增宿主夹具断言，待 CI 实际编译验证。普通 IPA Guest Loader 和通用 JIT-Less 仍未完成。

## 2026-12-07：独立 ARM64 解释执行入口

按要求从 Seal Box IPA 构建移除 ABI 1 夹具框架、内置模拟/探针界面和 JIT 探针按钮。开发回归夹具保留在独立工具目录，不再打包进该 Seal 构建。新增 BoxRuntimeEngine：复用仓库的 Unicorn TCI 静态库，在独立扩展中对标准 ARM64 MH_EXECUTE 实际映射 guest segments、执行 LC_MAIN，限制内存、指令数、时间，拦截中断，不把 Guest 地址映射到宿主，不请求 JIT。入口对动态链接、fixups、PAC、系统调用和 UIKit/SwiftUI 桥接明确拒绝或不支持。此为真实解释器的有限子集，不是通用 iOS 应用运行器；普通第三方 IPA 仍不支持。签名和真机执行尚未验证。生产发布门保持关闭。

## ARM64 动态链接子集

新增按 LC_LOAD_DYLIB 顺序解析包内依赖的 GuestImageGraph，支持 @loader_path、@executable_path、@rpath 和缺失弱依赖。解释器使用独立 guest 地址空间映射可达 MH_DYLIB，执行有限的 DYLD_CHAINED_PTR_64 / 64_OFFSET rebase/bind，并从导出 trie 查找符号。libSystem 的 strlen、memcpy、memmove、memset、memcmp 由受限 guest 内存 ABI 执行，不映射宿主地址或调用任意宿主符号。拒绝旧 dyld opcode、PAC、多链页、reexport、初始化函数、TLS、ObjC/Swift 元数据和未实现系统库。UIKit / SwiftUI 尚未接入；普通 iOS IPA 仍不能普遍运行。源码尚未经 Xcode 编译及真机验证；不包含模拟成功或测试界面。此前构建失败日志不可读取。

## 构建阻塞定位

GitHub Actions 47748178295 的 device-test job 146394683047 没有分配 runner（runner_id=0，steps=[]，耗时约 3 秒），因此不是已经执行的 Xcode 编译失败。该作业切换到仓库曾成功使用的 macos-15，记录实际 Xcode 和 SDK 版本，前置执行真实 C Loader 的 iPhoneOS SDK 语法检查。不降级运行目标，不跳过签名/归档检查。若仍无 runner，需检查 GitHub Actions 配额、账单和 runner 调度。LiveContainer 原生加载依赖独立进程、签名证书与实际系统支持；尚未适配 Seal 的权限与独立凭据边界。未开启生产发布。

## 传统 dyld 修复链

新增 LC_DYLD_INFO/ONLY 的指针型 rebase、普通 bind 及 eager lazy bind opcode 解释执行，支持有符号 addend、ULEB/SLEB、segment/offset、dylib ordinal，新增 chained fixup 多链页与全局 fixup 数限制。继续拒绝 legacy weak coalescing、threaded bind、PAC、构造函数/TLS 和 ObjC/Swift 元数据；不等同通用 UIKit/SwiftUI 运行。2026-12-07 构建 attempt 3 已成功分配 runner，Xcode 版本遍历导致 xcodebuild 退出 134；根据实际 runner 日志直接选择已存在的 26.3/26.2，避免调用其他版本。尚未取得本次编译通过证据。

## Guest 初始化及专用堆

接入真实 S_MOD_INIT_FUNC_POINTERS / S_INIT_FUNC_OFFSETS 初始化入口，按依赖顺序执行，拒绝循环依赖、跨映像初始化跳转及非法指针。所有初始化与 LC_MAIN 共用 1 秒运行预算；新增 guest 专用 8 MiB 堆、malloc/calloc/free/realloc/malloc_size，受控 C 桥接不泄露宿主内存指针；启动参数只含 guest 自身 argv[0]、空环境。未实现终止函数、TLS、ObjC/Swift 元数据或 UIKit/SwiftUI；不能用于通用普通 IPA。上一提交 2f4b11c 的实际云端 IPA 构建成功 (run 47754959142)，此新提交仍需独立编译、签名和真机验证。

## Objective-C 受限原生桥接

新增 BoxObjCBridge.m，调用实际系统 objc_lookUpClass、sel_registerName 和 Foundation 的类型化 Objective-C 消息；支持 NSString、NSNumber、NSArray、NSMutableArray 的限定接口、系统类符号绑定、普通 objc_msgSend 与明确支持的 selector stubs。Guest 只见不透明 token，原生对象由每次运行的 ARC 对象表持有；ARC retain/release 类入口仅提供运行期保活语义，不等同完整 Objective-C 引用计数。支持重定位后的 selector 字符串引用，不注册自定义类、category、常量 NSString、Block 或 Swift 元数据。仍不支持普通 UIKit/SwiftUI IPA，未进行 Xcode 编译和真机验收。保留原生产发布门。

## 原生签名模块运行路径（ABI 2）

复用已校验的流式 IPA 暂存、SHA-256 及 Mach-O 检查，在独立 Box 运行扩展增加原生模块模式。对声明 SealBoxNativeGuestABI=2、SealBoxNativeGuestModule 指向包内已检查的 Frameworks 动态库的可信开发者模块，调用系统 dlopen(RTLD_NOW|RTLD_LOCAL|RTLD_FIRST)，由 iOS dyld 处理签名与动态链接、Objective-C 类和 Category、ARC、Blocks、Swift Runtime；仅解析固定 SealBoxCreateViewController 入口并在主线程承载返回的 UIViewController（可为 UIHostingController）。不加载模拟夹具，不绕过系统签名验证，不要求 JIT。一个扩展进程仅尝试加载一个原生模块；模块有该扩展的权限，目录按 IPA 哈希区分但不是多 Guest 安全边界。此路径要求专门编译、签名的模块，不将 MH_EXECUTE 转换成 dylib，不能宣称普通 IPA 可运行；解释器自定义类、Category、Block、Swift、完整 UIKit 仍未完成。真机实际加载资格、UI 与隔离仍需验收。

## ARC 生命周期增量

解释器的 Foundation 对象桥接由执行期保活改为原生弱引用对象表、独立 Guest 强引用计数、自动释放池栈、retain/release/autorelease 以及 storeStrong、init/store/load/destroy/copy/moveWeak。弱存储通过 Guest 地址表管理，读取时检查原生 weak 是否已归零；不支持任意 Guest 类析构、Block 捕获及全部 ARC 优化 ABI，不声称完整 Objective-C ARC。原生模块模式则由 iOS 自身提供这些能力，是否能加载签名模块仍以真机结果为准。

## LiveContainer 功能对齐：运行选择与数据身份

对照已固定版本上游 LCAppModel.runApp、LCBootstrap.invokeAppMain、LiveProcess/main.m：上游按应用和所选容器 UUID 确定运行目录，并在原生进程使用 dyld；不是通用 Unicorn 解释器。Box 新增共享 BoxLaunchDescriptor，宿主选择容器后复制包含 guest UUID、container UUID、Bundle ID、IPA SHA-256 的版本化运行配置，独立扩展严格解码、校验 IPA 和 Bundle ID；原生 ABI 2 模块运行数据路径改为 NativeGuests/<guestUUID>/<containerUUID>，不因 IPA 更新变更。历史按哈希保存的模块数据不会自动迁移；扩展数据与宿主的克隆/备份/恢复目录仍不同步。继续保留独立进程和正常签名策略，不将外部 LiveContainer 作为 Box 的默认启动方式。上游原生主程序 Loader、JITLess 签名链、插件注入、完整应用生命周期与多任务仍未集成，不能将本次对齐标记为 LiveContainer 功能完整实现。

## 容器数据双向文件同步

新增共享 BoxContainerExchange：宿主导出所选容器的 Documents、Library/Preferences、Library/Application Support，运行扩展验证应用/容器 UUID、Bundle ID、IPA SHA-256、ZIP 路径和文件哈希后展开到独立会话目录。原生 ABI 2 入口使用该目录；关闭界面后调用可信模块 SealBoxFlushContainer（必须成功停止写入）生成返回 ZIP，宿主导入前与原始文件清单比对，宿主有变化即拒绝覆盖，使用同卷原子目录交换提交。缓存/tmp 不同步；没有新增共享 App Group、没有开放 Seal 凭据目录。需要用户文件交接，并非实时同步；普通 IPA Loader、完整系统容器 API 和真机同步验收仍未完成。旧扩展 NativeGuests 数据没有自动迁移。

## Box 原生运行链路：专属共享目录与独立进程请求

仅 opt-in Box 测试目标新增 group.com.mjorb.seal.box，主应用和运行扩展使用相同组，扩展不申请 widgets 组。签名器必须实际授权；ad-hoc capability 声明不是描述文件授权。BoxLibrary 在首次有权限时把原 Box 私有目录复制到组内 Store，保留源作恢复副本并写迁移标记；后续权限丢失拒绝读取旧副本。宿主管理操作与扩展共享 flock 排他锁，宿主准备真实 IPA 的版本化启动请求，独立扩展消费、校验 IPA、加载原生 ABI 2 模块，并直接将同一数据容器目录交给模块，不再要求 ZIP 或剪贴板。锁在首次 native dlopen 后由扩展持有至进程退出，避免管理层并发删除、回滚等。所有 Box 数据在共享组内，只允许可信模块；不是 Guest 之间的 OS 安全隔离。无 App Group 授权时仍可使用旧私有管理/文件交换路径（已迁移后不降级）。当前未接入 LiveContainer 的普通 MH_EXECUTE 原生加载、重新签名、HOME/Bundle hook 或完整应用生命周期，不能宣称通用 IPA 成功运行。云端编译及真机待验。

## Native loader / JIT-less / scene 分层

BoxJITLess 校验 ABI 2 模块路径、架构和签名条目，通过系统 dlopen 原生加载；BoxNativeLoader 固定入口、模块来源校验、持有加载句柄和运行锁；BoxSceneHost 使用真正 UIKit 子控制器包含关系。共享数据关闭时要求模块 SealBoxFlushContainer 成功，之后仍须结束扩展进程才能释放锁。打包门检查实际 Mach-O ad-hoc group 声明和 Info.plist，不将其视为真实 profile 授权。普通 IPA MH_EXECUTE 加载、JITLess 重签和系统级沙盒重定向未完成。

## JIT-Less 宿主证书重签（ABI 2）

新增宿主 BoxJITLessSigning：读取已安装 Box 扩展实际 CMS 证书，选择 Seal 已导入且匹配团队/序列号、未过期的身份；复用 CodeSignKit 对私有工作区的 ABI 2 IPA 重签，验证模块的 CMS/CodeDirectory 和团队后仅交付签名产物及 SHA-256。密钥和临时 PKCS12 不写入共享组。原 IPA 不修改，运行请求独立记录产物哈希，扩展完成准备后删除一次性产物。iOS 最终执行权限仍由系统判定。普通 MH_EXECUTE 转换和 pre-UIKit 生命周期未接入；不能把原生 ABI 2 重签等同 LiveContainer 通用 IPA 重签运行。待 CI 与真机验证。

## 普通 IPA 主程序原生准备（第一阶段）

对照固定上游 LCMachOUtils 的 LCPatchExecSlice：在已验证的私有副本中将标准 thin arm64 PIE MH_EXECUTE 准备为 MH_DYLIB，保留 PAGEZERO/依赖序号，记录 LC_MAIN 文件偏移到 SealBoxPreparedMain，使用 LC_ID_DYLIB 和 loader-relative 依赖路径。不使用上游的无效加载命令、链接校验绕过或 JIT。拒绝不支持的架构、加密、重复依赖、特殊入口及不兼容布局。复用宿主已有证书重签并校验主映像签名，导出明确标识为准备产物的 ZIP，而非安装 IPA。此阶段还未连接早期 LiveProcess、系统 Bundle/Home/Defaults 映射和 UIApplicationMain。任何加载资格仍须由真机 iOS 验证；不能把准备成功当运行成功。

CI 增加 Xcode 实际生成的 arm64 iOS executable 转换回读、原始代码字节与依赖顺序比较，以及本地 ad-hoc 签名结构验证；该检查不代表真机可加载。

## 原生准备包二次准入与签名校验

新增明确的 preparedMain 回读模式：普通 IPA 导入拒绝已转换的准备包，准备包校验重新解析 MH_DYLIB、LC_ID_DYLIB、签名范围和入口所在的可执行代码节。签名器对实际主映像和已发现的全部嵌入 dylib/framework 映像逐一验证 CMS、CodeDirectory 及签名身份，再重新解包并比较 LC_MAIN 入口记录。当前校验器仍有整块数据处理限制，保守限制单映像 128 MB；不把签名结构验证当作设备执行授权。未启用普通 IPA 运行，仍需早期独立进程、系统重定向和跨进程 UIApplication Scene 集成。新增非代码偏移拒绝测试，待 CI。

## BoxTweakLoader：原生 ABI 2 插件实际加载

启用的插件按管理清单顺序重新核对大小、SHA-256、Mach-O 兼容性，复制到宿主私有重签工作区 Frameworks 下的 UUID 文件名，原 IPA 和插件文件不变。CodeSignKit 重签并逐个验证，归档回读再次核对签名条目及签名后字节。共享请求携带明确插件 UUID 清单，独立扩展验证对应映像后在 Guest 模块加载完成、界面入口执行前调用正常 dyld；句柄保留至进程结束，失败不重试。不重签的共享启动若启用插件则明确拒绝，禁用插件不参与。仅支持可信 ABI 2 模块和兼容依赖布局的 dylib，不等同普通 IPA 的通用 TweakLoader。IPA 打包暂停保持不变；待 CI 和真机验证。

## 独立早期原生主入口（编译目标）

新增 BoxEarlyRunner 独立 iOS application 编译目标（不嵌入 Seal、不生成 IPA），从真实 main 消费专用已重签请求，校验哈希、主程序入口和容器，设置 HOME/CFFIXED_USER_HOME/TMPDIR，调用系统 dlopen 后按实际 dyld image 路径、可执行节和 dladdr 验证原 LC_MAIN 地址，再调用 Guest main；不自行启动 UIKit、不修改系统 dyld 或签名策略。Seal 宿主提供 prepareEarlyMainLaunch 接口，普通 ExtensionKit 不消费早期请求；尚未接入启动 UI 或独立进程的真实激活、远程 Scene。环境变量不保证系统 NSHomeDirectory/NSBundle/CFBundle/UserDefaults 的重定向，权限和签名仍须真实设备验证。CI 编译独立目标，不代表已运行。保持 IPA 打包暂停。

## 早期进程 Foundation 身份和标准偏好

在 BoxEarlyRunner 中、真实 Guest dlopen 之前，安装独立进程的 NSBundle.mainBundle class method 与 NSUserDefaults.standardUserDefaults 映射。标准偏好以所选容器 Library/Preferences/SealBoxStandardDefaults.plist 为唯一持久文件，锁内原子提交、注册默认值不持久化，常用 typed API 和 persistentDomain 支持。CFBundleGetMainBundle 单独回读并记录是否仍为 runner 身份；不改写系统私有缓存，不声明 CFPreferences、显式 suite、系统签名身份或完整 UserDefaults API 已重定向。原有 Guest 自带偏好文件格式未迁移。新增 macOS Foundation 多进程持久化及容器隔离测试；尚未通过 iOS 真机验证。未实现普通 IPA 的内嵌独立进程激活及跨进程 Scene。IPA 暂停保持。

## 跨进程真实运行阶段回传

共享启动请求带唯一 UUID，宿主只读取匹配请求的原子 RuntimeStatus.json；独立进程在实际消费、返回原生控制器、UIKit 容器 viewDidAppear、扩展 Scene inactive/background、模块成功 flush 等节点回传。早期独立目标记录准备调用及主入口返回。失败不冒充成功；没有状态不是进程已退出的证明。该回传不是完整 UIApplication 生命周期，也不提供普通 IPA 的远程 Scene 激活或输入转发。仅既有 ExtensionKit ABI 2 界面使用真实 UIKit 控制器承载。IPA 暂停保持，待编译及真机检查。

## 早期 Guest 生命周期观察与偏好文件兼容

BoxEarlyRunner 在原入口调用前订阅本进程真实 UIKit UIApplication 启动、活跃、后台、前台及 UIWindow 可见通知，将对应状态写入匹配请求的诊断记录；不创建第二个 UIApplication，不等同远程 Scene 激活或输入转发。标准偏好优先使用安全 Bundle ID 对应的 Library/Preferences/<bundle-id>.plist；旧 SealBoxStandardDefaults.plist 仅在原域不存在时迁移，保留旧文件，已有原域优先。新增迁移、旧值删除后重启及原域优先的 macOS Foundation 检查。CFPreferences 直接调用、CFBundle 主身份、Seal 内嵌普通 Guest 进程激活、远程 Scene 仍未实现，待真机验收。

## ExtensionKit 真实远程 Scene 激活回调

Box 宿主将 EXHostViewController 的实际系统激活/断开 delegate 接入独立连接状态，按请求 ID 重建承载目标，销毁时解除 delegate 和 configuration。连接成功与 Guest 执行状态分别呈现，避免把已发布的启动请求或扩展激活误当普通 IPA 运行成功。此处仅为系统授权的 ExtensionKit 原生模块路径，BoxEarlyRunner 普通主程序的宿主内嵌启动和 UIApplication 远程 Scene 仍未接通。不引入额外应用，不修改系统验证策略。待 CI，保持 IPA 打包暂停。

## BoxLiveProcess 独立进程激活与原生 Scene 实验链路

新增嵌入式非 UI ExtensionFoundation 目标 BoxLiveProcess（并非额外安装的应用），Seal 通过 AppExtensionProcess 创建真实系统扩展进程、NSXPCConnection 只传递单次启动 UUID，消费前后二次核验共享请求；仅按实际 XPC 连接 PID 查找系统进程身份，并调用系统原生 UIApplication Scene hosting controller，交给 Seal 的 UIKit 容器。系统远程控制器承担原生事件派发，未模拟触摸或键盘。Guest 复用 BoxEarlyRunner 真实主入口，拒绝已初始化 UIApplication 的进程。普通原生准备产物使用新扩展实际签名证书。无需伪造 extension point、不禁用 XPC 安全校验、不改变系统 dyld/签名权限。Scene API 非公开，系统可能拒绝；独立进程创建、XPC、原始 Guest 主入口、远程控制器均需实际编译与运行核对，尚不声称成功。保留原 ABI2 路径与 IPA 打包暂停。

## BoxLiveProcess 扩展编译边界修正

专项 CI 47868550300 拒绝 APPLICATION_EXTENSION_API_ONLY=NO。非 UI 扩展不再编译独立应用的 BoxEarlyRunner 源码或调用不可用于扩展的 UIApplication.sharedApplication；恢复 YES。XPC 独立进程保留一次性请求、UUID、路径和运行锁校验，消费后仅清理本次专用重签副本，明确回传普通 UIApplication 启动未获支持并记录失败；宿主校验返回 PID 且不建立虚假 Scene。独立 BoxEarlyRunner 应用的原生主入口及既有 ABI 2 路径不变。普通 IPA 在 Seal 内启动仍是阻塞项；不能将扩展预检当作 Guest 执行成功。IPA 打包继续暂停，待 Xcode CI 与真机验证。

## 标准偏好对象快照修复

持久域提交使用实际序列化后的不可变属性列表快照更新内存，避免调用方修改嵌套可变对象导致内存状态偏离已原子保存的文件；注册默认值同样复制为不可变快照，仍只在内存有效。新增调用者修改数组后的读取断言及跨进程持久化、注册值不落盘断言。仅影响现有标准 UserDefaults 实现，不声明直接 CFPreferences、系统 Home 或 CFBundle 已重定向。待 macOS Foundation CI 执行，IPA 打包暂停不变。

## Swift 并发编译修复

专项 CI 47873214437 在 BoxNativeGuestSession 的 AppExtensionProcess.Configuration 跨 actor 传递处失败。将配置构造移至 nonisolated 异步工厂，回调显式 Sendable 并回到 MainActor 更新会话；保留严格并发检查。合并已准备的偏好快照回归修复。待 Xcode 验证，未取得真机结果。

## Scene 桥接编译冲突及偏好写入失败回归

专项 CI 47883201757 已通过六轮 Foundation 标准偏好检查（CF 主 Bundle 匹配仍为 0）；Xcode 在 BoxGuestSceneBridge.m:68 因不同 SDK 类的 identity selector 声明冲突退出 65。将进程 handle 的 identity 声明限定在具名协议，显式按该接口调用，保留原有系统身份解析及授权检查。新增真实文件系统写入失败时内存旧值保留、synchronize 失败及恢复后重新提交的 Foundation 回归断言。普通 IPA 原生启动/远程 Scene 仍未完成；待新 CI 验证，IPA 打包暂停不变。

## CoreFoundation 显式 Guest Bundle 与路径校验

独立 BoxEarlyRunner 在安装 Foundation 身份前使用公开 CFBundleCreate 验证实际 Guest Bundle 标识和解析后的路径；提供持有引用的 BoxCopyGuestCFBundle 给显式调用方使用，新增真实 CFBundleCopyResourceURL 资源读取测试。CFBundleGetMainBundle 的诊断现在同时验证路径与标识，避免同名 Bundle 假阳性。早期运行额外记录 NSHomeDirectory 和 NSTemporaryDirectory 实际路径是否匹配容器。此增量不重定向系统 CFBundleGetMainBundle、CFPreferences、Home API，也不宣称透明运行普通 IPA；待 macOS/iPhoneOS CI 执行。IPA 打包继续暂停。

## 标准偏好域枚举与注册域读取

专项 CI 47894865456 两次 Xcode 构建成功，六轮 Foundation 检查通过，CF 主身份仍不匹配。本轮补齐标准偏好的 persistentDomainNames、volatileDomainNames、注册域读取和清除，避免这些调用继承宿主域枚举；新增对应断言。其他 volatile domain 设置、显式 suite、直接 CFPreferences 和普通 IPA 进程激活仍未完成。新代码待 Apple SDK CI，IPA 暂停不变。

## 注册临时域替换与隔离

专项 CI 47915319660 六轮 Foundation 检查和两次 Xcode 构建通过，CF 主身份仍为 0。新增 setVolatileDomain:forName: 对 NSRegistrationDomain 的不可变快照替换；其他域明确拒绝而不落入宿主实现。测试覆盖替换、调用者变更、拒绝未知域和重启后不持久化。仅支持注册域，不声称任意临时域、CFPreferences 或普通 IPA 启动已实现。新测试待 Apple SDK CI，IPA 暂停不变。

## 标准偏好 suite 搜索列表边界

专项 CI 47927615606 六轮 Foundation 检查、两次 Xcode 构建通过，CF 主身份仍为 0。标准偏好单容器实现不支持附加 suite 搜索列表，显式拒绝 addSuiteNamed，removeSuiteNamed 不转发至宿主；不从宿主管理偏好查询 forced 状态。新增对应回归断言。此为隔离边界修正，不是显式 suite 初始化、系统 CFPreferences 或普通 IPA 启动实现；系统管理偏好语义不在该自定义存储中提供。待新 CI，IPA 打包暂停不变。

## 显式 CoreFoundation 类型偏好桥接

专项 CI 47938343728 两次 Xcode 构建和六轮 Foundation 检查通过，CF 主身份仍为 0。新增 BoxCopyGuestPreference/BoxSetGuestPreference，供主动接入的可信原生模块使用 CF 类型读写所选容器的同一持久域，复用原子提交及锁，返回真实写入结果，不读取注册默认值。测试覆盖双向读取、删除、重启及写入失败。未替换系统 CFPreferences 符号，普通 IPA 无需修改即可透明使用的目标仍未实现；独立 Guest UIApplication 启动仍受扩展 API 限制。新测试待 Apple SDK CI，IPA 暂停不变。

## 显式 CF 偏好多键事务

专项 CI 47965938513 六轮 Foundation 检查、两次 Xcode 构建通过，CF 主身份仍为 0。新增 BoxSetGuestPreferences，先验证并冻结更新字典和删除列表，再在同一锁内原子提交一次；同键删除优先。回归覆盖非法删除键、文件写入失败不改变旧值、重启持久化。仅供主动接入模块使用，不替换系统 CFPreferences，不改变独立进程授权或 IPA 暂停状态。新测试待 CI。

## BoxLiveProcess 单次启动请求撤销与早期主入口失败处理

专项 CI 47974435680 六轮 Foundation 检查及两次 Xcode 构建通过，CF 主身份仍为 0。宿主中断或取消尚未消费的独立启动请求时，在运行锁内只撤销匹配 UUID 的请求及其专用签名副本，不触碰其他请求或原 IPA；消费必须有匹配的 requested 状态。独立应用 Runner 在调用 dyld 前的失败会清理本次解包目录，非零 Guest main 返回标记失败。增加 iOS 单次请求撤销、其他请求隔离及消费后不撤销测试。Apple App Extension Programming Guide 明确扩展不能访问 UIApplication.sharedApplication；AppExtensionProcess 仅管理扩展进程，并非普通 application 进程启动 API。当前非 UI 扩展仍不能启动普通 IPA，未绕过系统授权，也没有实现远程普通 UIApplication Scene。新代码待 CI 和设备验证，IPA 打包暂停不变。

## 全局 CI 已签名包安装回归修复

48038997986 专项通过；48038997647 全局失败，已签名包安装七个用例因 Original.ipa 不存在而抛 ENOENT。AppFileStore.fileURL 仅校验路径范围，不保证文件存在；安装插件核验分支先调用 exists，再读取原包，原包不存在时使用已有的签名归档核验路径。保留显式预期插件清单优先级及全部归档验证，原包存在但损坏仍报错。现有七个失败用例覆盖此路径，待 CI 重跑。其他 UI 和 mutation guard 失败尚待定位；不关闭验证，IPA 暂停不变。普通 Guest 真机启动仍未完成。

## 2026-12-08：授权恢复 Box 专用测试 IPA

全局 CI 48053520785 的 1333 项 Swift 测试出现 53 个问题，UI 13 项测试出现 16 个失败断言，Release Safety mutation guard 也未通过。修复共享 Anisette 终局失败被当作可重复续签的问题，原始及分类后的 SEAL-ANI-116 均结束本轮重试，新增分类回归断言；其余全局失败尚未修复。用户明确要求打包查看，专用 Box 测试流程恢复版本化未签名 IPA，沿用已有编译、包结构、身份及 SHA-256 检查，不生成更新清单；标准包和正式发布仍暂停。不代表普通 IPA Guest 启动已完成，待 CI 与实际设备验收。

## 2026-12-08：真机反馈 UI 与证书选择修正

应用、软件源、Box 共用根页标题、顶部间距、搜索栏缩放与行占位；Box 补齐底栏背景与主题色，复用现有列表和抽屉尺寸。付费证书使用系统多选 fileImporter，可分次追加 P12、描述文件及 ZIP（每个 ZIP 一份 P12），同密码多证书批量验证后一次写钥匙串；读取错误不污染原选择，去重、限制文件大小，保留证书和描述文件匹配验证。新增混合多选、跨次追加、去重及失败原子性测试。尚待 Xcode 与真机文件选择、视觉验收；普通 Guest 启动仍未完成，正式发布仍暂停。

用户指定本次 UI 与证书导入修复测试包版本为 1.1.1.4；仅修改专用测试构建版本，标准发布版本与 main 不变。待实际构建及产物校验。

## 1.1.1.4 交付后恢复编译检查及全局回归修复

48162169612 专用测试 IPA 构建成功；48161623974 全局 Swift 1335 项、52 个问题，安全检查亦失败。已定位酷卡已知源缺少 unlockURL 时数字分类丢失，恢复仅已知源的分类回退，保留源自带标签优先及其他源原规则；新增标签优先断言。修复两处 mutation guard 报错：先执行 mutating 调用再断言返回值，原授权断言不变。恢复既有 SEAL_COMPILE_ONLY=1 专项构建路径，暂停后续 IPA 打包。新代码待 Xcode CI；普通 Guest 真机启动仍未完成。

## 批量续签缺账号提示修正

48180240666 专项两次 Xcode 编译、六轮 Foundation 检查通过，CF 主身份仍为 0；48180240623 全局 1335 项测试有 51 个问题，UI 与安全门仍失败。缺账号且已知原团队时，空账号库提示明确添加 Apple ID 并保留原团队限制；不修改账号解析或授权逻辑。新增文案回归断言。其他队列策略冲突尚待审查。普通 Guest 启动仍未验收，IPA 暂停。新测试待 CI。

## 双重认证恢复引导回归

48190239994 全局编译及签名测试通过，Swift 1336 项、50 个问题，UI 与安全门失败。恢复 3018 专用提示：明确中断后的验证码作废、保留账号和证书、重新验证及条件式签名续跑，保留原始错误详情。认证分类、手动重试和授权不变；现有四个失败用例覆盖此合同，待 Apple SDK CI。普通 Guest 启动仍受扩展 API 限制，IPA 暂停。

## 证书签用户反馈：Box 背景及导入

Box 测试 Release 原先应用列表的导入菜单仅 DEBUG 生效，现与 Box 根页相同条件 DEBUG || BOX_RUNTIME_TEST；已安装非 Seal 应用在原始 IPA 仍可用时也提供导入，不依赖 Apple ID 或 P12 类型。Box 根页与应用页共用复制式文件选择器，接受 IPA、ZIP 或通用数据类型，仍执行原有归档、加密、架构、路径及哈希检查；清理临时副本并在抽屉退出后再呈现更新选择器。测试版 Box 根页取消不必要的 NavigationStack，完整页面填充现有 SealBackdrop 主背景并隐藏系统滚动背景，不改变全局颜色。未确认用户实际导入失败的具体错误码，待证书签设备真机验收；不修改共享组授权，不宣称普通 Guest 可运行，IPA 打包保持暂停。

## 2026-12-09：用户授权本次修复版测试 IPA

Box 背景与证书签导入修复 bb51e5a 的专项编译 48201181460 已通过。用户明确要求打包，本次继续使用 1.1.1.4，构建号增加至 2 以区别旧包。专用工作流仅对本次明确授权的推送运行既有 IPA 校验及上传步骤，其他推送保持纯编译；不发布更新清单或正式包。实际 IPA 产物及证书签真机验证仍待完成。

## 2026-12-09：修复本次测试包构建号冲突

48221084138 早期 Runner 编译通过，但打包脚本在版本校验阶段拒绝 Build 2：Seal 的既有 release-config.sh 要求所有版本构建号固定为 1。本次恢复 1.1.1.4 / build 1，以源码提交和 SHA-256 区分新版与历史包，不更改或绕过版本校验。仅本次授权推送执行专用测试 IPA 打包，其他推送仍纯编译。实际新产物待 CI 确认。

## 批量续签待导入记录回归

48223591977 专用授权测试 IPA 已成功打包并上传。全局 48201181440 的 RefreshPlannerTests 四个断言失败：待补原 IPA 的恢复记录被加入批量队列。恢复队列入口过滤 needsIPAImport，保留应用列表候选判据、单项描述文件续签及缺账号提示，不改变签名授权。现有三项测试覆盖无目标、完整描述文件目标及补导入后恢复队列；待全局 Apple SDK CI。后续推送不触发 IPA 打包。普通 Guest 真实启动仍未验收。

## 2026-12-09：按用户要求从零重构 Box

本次移除旧 Box 全部专用实现、原型、测试与构建目标及其 UI 入口；保留 Git 历史、既有设计规格、上游开源参考、Seal 通用签名和文件能力。未执行设备文件删除或迁移，旧容器数据留待未来明确的兼容迁移。保留正常 IPA 验证及打包暂停，取消过去的特例。旧的未合入重构提交 5cda504 不再使用。下一阶段仅重建 UI，参照用户确认的 Box 首页、启动按钮和六行应用操作抽屉，真实导入与运行另行实现，不伪造应用和启动。普通 IPA 原生运行尚未实现。本次 Apple SDK 编译待 CI。

## 从零重构：图像 2 Box 首页

依据用户 2026-12-09 确认图像 2，新建独立 BoxHomeView 与 UI 展示模型，不恢复任何旧运行实现。使用软件源同款 SealRootPageHeader、SealRootSearchField、SealAppListRow/Card/Divider 和间距，系统白底并适配深色，列表显示真实模型的名称、版本、Bundle ID，右侧主题色胶囊启动按钮，无日期、时间及大小。UI 通过可选回调与后续服务解耦；生产初始空库，未接入操作明确提示，示例只在 DEBUG Preview。恢复源/应用/Box/我的四个原生 Tab，移除 TabView 外层宽度约束，iOS 18+ tabBarOnly、iOS 26+ 系统滚动收起，保留旧系统原生布局。新增导航与搜索测试；尚未真机测量 Tab 宽度和渲染，不声明 IPA 导入或运行完成。IPA 打包暂停。

## 从零重构：一级应用操作抽屉

用户要求直接复用签名抽屉，不重复设计。将 AppSigningSheet 现有应用身份头部、紧凑信息卡和通用设置行提取为 SealAppOperationIdentity/Card/SummaryRow，签名页调用公共组件，原签名操作、认证、隐私保护及 Bundle ID 高亮逻辑保持不变。Box 首页点应用或长按应用操作打开新 BoxAppActionDrawer；复用 SealDrawer 标准档位、56pt 应用图标、42pt 信息行、14pt 卡片与实心按钮圆角、54pt 主按钮高度及固定底栏。六行依次为 App 名称、App 图标（使用原图/已自定义）、Bundle ID（只读，无箭头，复用长按复制）、容器管理、运行设置、插件；底部纯文字启动应用及红色移除应用。缺少真实元数据用 —，仅 Debug Preview 填示例；未接入的操作明确提示，不执行假启动或假修改，未来删除回调须二次确认。新增展示数据测试。二级页、实际导入和运行暂未实现，Apple SDK 编译及视觉验收待验证，IPA 打包暂停。

## 2026-12-09：清除旧 Box 的 DEBUG 残留引用

48242092108 的 compile-gate 与 signer-tests 通过；swift-regression 在 AppSourcesRootView.swift:2519 因已移除的 BoxLibrary 引用导致 DEBUG 编译失败，测试未执行。移除旧 DEBUG 导入菜单、方法、成功提示和状态，不恢复旧引擎，不影响普通源下载及签名导入。Release Safety 仍有既存 mutation anchor missing 和 guard failed，未关闭或弱化检查。新提交待 CI 复测；IPA 打包暂停，未执行设备数据迁移。

## 从零重构：二级容器管理抽屉

按用户最终确认效果图实现 BoxContainerManagementDrawer：同一系统 Sheet 内切换一级/二级，不叠加抽屉，复用 SealDrawer、SealAppOperationCard、SealAppOperationSummaryRow、主按钮及长按复制。无顶部统计卡、应用名、独立容器列表、添加按钮和装饰图标。容器名、容量·时间单行左右对齐，仅容器选择行有箭头，使用原生 Menu/Picker；容器路径与选择行合并同卡、单行右对齐并长按复制；新建容器菜单合并创建空白和克隆当前，保留重命名、导入/导出备份、清理缓存和删除。14pt 常规主文字、13pt 次级颜色、42pt 行高、14pt 卡片圆角与签名一致；危险文字使用 Seal 危险色，其他沿用主题。底部完成返回一级。引入真实数据快照及有目标 ID 的操作回调，不生成假容器、假路径或假成功；缺少服务明确提示，清理/删除二次确认，禁止删除最后一个及操作运行中或未知状态容器。新增模型测试。仍未接入实际文件/存储/运行，Apple SDK 与真机视觉待验证。既有全局 48247300436 compile-gate 和 signer-tests 通过，swift-regression 和 release safety 失败，未弱化任何校验；IPA 打包暂停。

## 从零重构：二级运行设置抽屉

根据用户确认的运行设置模型图，接入一级应用操作同一系统 Sheet，复用 SealDrawer、SealAppOperationCard、SealAppOperationSummaryRow、主题色及固定完成按钮。三组分别为运行模式/渲染引擎/进程架构，JIT/调试日志/崩溃捕获/后台运行，数据隔离/系统权限。系统权限只读，不提供权限模拟；数据隔离由真实容器服务提供，只读，不重复创建数据隔离入口。设置值和支持选项由服务快照提供；未知显示 —，无服务或未知/运行中禁止修改，不显示假开启或假生效。用户交互通过应用级回调传递，未实现持久化或 Guest 运行。仅 DEBUG Preview 示例。新增模型测试；Foundation 独立模型检查通过，Apple SDK 编译待 CI。上一轮 48259371230 compile-gate/signer-tests 通过，Box 首页与容器共 6 个 XCTest 通过；全局 swift-regression 仍失败（1325 Swift 测试 37 issues，14 UI 测试 20 failures），未弱化验证；IPA 打包暂停。

## 从零重构：共用签名 App 名称、App 图标子抽屉

按用户明确要求直接调用既有 AppNameEditorSheet 和 AppIconSelectionSheet，不另建 Box 编辑页面；复用紧凑档位、名称校验、保存/取消、照片/文件/原图入口。共享组件只增加可选保存失败文案及图标说明文案，签名默认保持原样。Box 图标选择沿用签名的关闭后再呈现系统选择器时序；校验图片、显示失败、通过按应用 ID 对应的异步回调等待真实保存；无服务不读取图标、不假保存，不修改签名记录、Guest Bundle 或原 IPA。生产资料仓储尚未接入；本次只完成 UI 及回调接线，待 Apple SDK CI 和真机验证。上一提交 48265861016 compile-gate、signer-tests 成功，swift-regression 与 release safety 失败。插件按用户最新要求暂缓，保留原入口；IPA 打包暂停。

## 从零重构：Box 文件选择与真实 IPA 导入

按用户要求 ID 签、证书签使用同一导入路径，不读取或依赖账号、证书、描述文件类型。生产 RootTabView 使用 BoxLibraryHomeView，复用签名页 SealLocalFilePicker 的系统复制模式、多选、IPA/ZIP/data 类型及 SealPickedFileCopy 清理；复用 AppFileStore.stage/cancel 和 IPAParserService（包括原有嵌套 ZIP、路径、元数据、加密警告检查），真实导入进度及错误反馈。独立 Application Support/Seal/BoxV2/Library 每应用 UUID 目录原子提交 Original.ipa、Record.json、默认容器目录；SHA-256 去重，重启读取真实记录，不修改正常待签名库或旧 Box 数据。导入仅保存原包及资料，解析器警告不代表兼容性或可运行保证；启动前仍必须完成实际架构、加密、签名及安全检查。容器操作与运行设置持久化、源/应用页导入入口和 Guest 启动仍未接入。未执行真机 ID 签/P12 证书签验收。插件暂停，IPA 打包暂停，main 不变。前一提交 CI 48307213265 尚排队，本次按用户明确要求继续提交，新的 Apple SDK 编译待验证。

## 2026-12-10 真机反馈：容器路径完整显示

用户要求容器路径不得缩略。共用 SealAppOperationSummaryRow 增加默认关闭的可选多行值模式，仅容器路径启用；原字号自然换行、行高随内容扩展，保持右对齐及长按复制完整路径，其余签名和 Box 摘要行保持原样。首页纯文字启动按钮已在前一提交移除播放图标。仅调整 UI，不修改实际路径、原包、签名或运行逻辑。此前 1.1.1.4 测试产物不含本次修正；待 CI 和真机验收。
