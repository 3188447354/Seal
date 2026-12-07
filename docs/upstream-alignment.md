# Box｜独立早期进程与远程 Scene 实验链路

- 对照 LiveContainer 的 LiveProcess/main.m 与 AppSceneViewController.m，沿用真正的独立进程和系统原生 Scene 宿主概念。Seal 使用自己的 ExtensionFoundation extension point 和系统 AppExtensionProcess、普通 NSXPCConnection，不采用上游私有 dyld patch 或 XPC 解码验证关闭；按实际连接身份尝试系统 Scene 承载。保持既有签名安装路径不变。

# 2026-12-07｜证书 OTA 恢复标记识别

- 用户要求恢复 1.1.1 的安装体验。移除近期新增的证书专用本机代理状态与设备清单核对，证书 OTA 回到共享的签名包标记声明确认路径。系统类型声明的残留存在误确认风险。

# 2026-12-07｜OTA 安装产物确认补充

- 沿用 SideStore 在设备确认后提交安装记录的原则。证书 OTA 额外使用系统安装代理返回的包标记核对安装产物，本机可读取时先核对当前 Bundle。未确认时保留事务供之后核验。

# 2026-12-07｜付费证书撤销校验

- LCSign 的证书能力中有 OCSP 查询入口。Seal 复用 Apple Security 的系统信任和 OCSP 校验，由系统验证响应与签发链，仅把明确的撤销错误展示为「已撤销」。没有完成撤销核验时展示「暂未确认」。

# 2026-12-07｜证书 OTA 多描述文件选择与回读确认

- 沿用 LCSign 的逐目标匹配和单份复用，参考 Apple TN3125 将仅供 App Store 出包及已知不覆盖当前设备的描述文件在排序中后置。单份描述文件和 IPA 标识仍由现有 SideSign 流程处理。
- 沿用 SideStore 在设备写入得到确认后才更新本地记录的原则。Seal 的证书 OTA 由 iOS 处理，本机按目标回读已安装产物的唯一标记并排除未安装的占位项。

# 2026-12-07｜LCSign 证书签名行为对照

- 对照 LCSign 1.4（9）`ZBundle::SignAssetForBundleId` 和 `ZSignAsset::EntitlementsForBundle`。主应用与扩展可共享唯一描述文件，多份描述文件逐目标匹配。固定签名标识直接取自描述文件，与是否编辑 Info.plist 的 Bundle ID 分开。Seal 复用现有 SideSign 签名和本机 OTA 流程。

# 2026-12-06｜证书签名保留 IPA 标识，OTA 由 iOS 核验

- 撤回上一条的自动 Bundle ID 选择。沿用 SideSign 的按目标签名和原样嵌入描述文件流程；没有覆盖目标 ID 的描述文件时，仍以实际目标 ID 生成签名，但不复制另一应用的专属权限。Apple TN3125 所述的描述文件验证仍由系统执行。

# 2026-12-06｜签名前选择描述文件覆盖的应用标识

- 依据 Apple TN3125 的固定与通配 App ID 规则，Seal 先保留受授权的原 Bundle ID，未覆盖时才按证书的描述文件选择新应用的标识。SideSign 按选出的实际目标签名，普通应用的覆盖更新沿用已装标识。

# 2026-12-06｜证书签名 OTA 交给 iOS 验证

- 依据 Apple TN3125 和无线分发文档，嵌入描述文件用于构建签名，安装授权由 iOS 检查。Seal 的证书签名入口将已签 IPA 交给现有 HTTPS 清单和 OTA 流程，本机只校验 IPA 结构与归档哈希。历史记录缺到期时间或标记已过期时也可向 iOS 提交同一份签名包。

# 2026-12-06｜恢复快捷指令添加与续签入口

- 继续由系统快捷指令负责蜂窝切换，沿用 SideStore 按 Wi-Fi 状态选择续签流程的做法。Seal 的「续签全部」保留原有指令调用，添加按钮统一使用后台配置的 iCloud 分享页，系统动作继续供手动选用。

# 2026-12-06｜蜂窝重签准备与本机快捷指令

- 复用 SideStore 分离 Apple 账户请求与设备写入的做法。全量重签扩展 Seal 自身的安装事务，保留确定的 IPA 指纹和待安装状态，避免中断后再次签一份或重复发出系统安装请求。
- 按 Apple 的 App Shortcuts 方式从已安装的 Seal 发布本机动作，公开组合指令继续使用 iOS 的蜂窝数据系统动作。OTA 仍遵守 Apple 对受信任 HTTPS 的要求，取得可用凭据后接续原安装请求。

# 2026-12-06｜续签提交、有效期和中断恢复

- 对照 SideStore `RefreshAppOperation` 在设备写入后更新本地记录，以及 `CellularRefreshManager` 把联网准备与本机写入分开的做法。Seal 沿用现有的逐份读回和签名产物标记，新增补齐安装提交标记，在 iOS 确认前保留原安装身份，并在批量恢复时保留同一轮已确认的结果。
- Seal 的完整重签和仅更新描述文件统一取证书及保留目标的最早有效期。续签只要求 Apple 新发的描述文件延长应用有效期，独立的证书选择规则沿用当前实现。

# 2026-12-05｜重导 IPA 后核对上一笔安装

- 继续沿用 SideStore 的设备安装服务。Seal 的跨启动安装事务恢复有独立的签名产物标记与旧记录约束。旧记录被删除后，新安装仍先核对设备端上一笔产物、等待窗口和原生调用状态，避免并行提交安装。

# 2026-12-04｜iLoader 复合配对文件与旧系统验证

- 对照 iLoader `src-tauri/src/pairing.rs` 的合并导出和 SideStore `resolveDiscoveredRemotePairingPort` 的本机广播查找。Seal 对复合文件保持两个协议；使用 RemotePairing 起步，旧系统也可使用同文件的完整 Lockdown 凭据。后续检查优先走同一份凭据已经验通的传输，仍以当前设备身份和安装服务结果为准。

# 2026-12-04｜设备连接重试与重新配对入口

- 对照 SideStore `MinimuxerWrapper.withRemotePairingRetry`，沿用 Seal 已有的端口复查和前台自动重试。设备页以设备服务验证结果显示签名和续签可用，重复失败才提供重新配对入口，已有配对记录由明确拒绝判定处理。

# 2026-12-04｜续签前置条件与失败提示

- SideStore 的 `RefreshAppOperation` 在写入描述文件前检查执行条件，并把底层失败交给流程报告。Seal 保留既有签名身份和续签方式，在整轮没有可执行应用时直接结算账号或 IPA 前置条件。
- 单项与批量续签统一归类已识别的设备连接异常。账号恢复仍由原团队和本机可用账号决定，续签列表保留每个应用的实际恢复步骤。

# 2026-12-03｜手机端签名与 Watch／App Clip 目标

- 按 Apple 的 [Bundle ID 配套标识](https://developer.apple.com/documentation/xcode/changing-the-bundle-identifier) 与 [描述文件授权规则](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)，真实配套目标需要独立验证可签的身份与授权。按用户选择，Seal 完整签名自动移除副本中的 Watch 和 App Clip，复用原有的 App Clip 权限清理、工作区和签名产物验证。
- SideStore 在操作前检查现有设备连接。Seal 前台检查和预热只探测现有路径，手动连接检查、签名和续签可按需主动恢复内置回环。
- 复用 Seal 既有插件依赖解析和 Mach-O 必需加载项判据。缩减签名副本前确认主应用和保留组件不会丢失必需库或文件链接，不移动配套组件中的代码。

# 2026-12-03｜设备连接失败后的前台自动检查

- 对照本地 SideStore `CellularRefreshManager.waitForMinimuxerReady`，设备端就绪须有连接探测结果，发现 VPN 接口只用于配对前提示。Seal 复用现有设备通道、UDID 核验、失败分类和同一轮探测的内部预算。前台仅对瞬时失败延时再检查，签名抽屉点重试前再次核对当前路由。
- 本轮沿用 SideStore 在操作前验证实际设备连接的做法。Seal 在每次握手和结果交接时比对路由，批量结果复用现有队列选择与安装核验规则。

# 2026-12-03｜逐组件验收与可回导插件依赖

- 对照 Xcode 将链接、嵌入、签名分开，以及 SideStore `ResignAppOperation` 重新读取签名后的包。Seal 复用同一个 ZIP 结构验证入口，在原生和 OTA 安装前核验有签名记录的组件。编辑后的分享在最终归档回读插件组件与加载引用，正式签名输出额外核验证书签名。
- IPA 插件提取走已有 Mach-O 加载引用解析，自动纳入包内已识别的插件依赖，保留原始应用的其他组件边界。

# 2026-12-03｜插件移除的弱符号查找

- Apple dyld `Loader::resolveSymbol` 将编号依赖、平坦查找和弱定义合并分开。Seal 对 chained 弱查找按符号名检查待移除 Mach-O 的导出，继续阻止删除会使编号依赖错位的加载项。Apple 的实现见 [dyld Loader](https://github.com/apple-oss-distributions/dyld/blob/main/dyld/Loader.cpp)。
- 提取继续复用 IPA 原文件、配套筛选规则与资源。注入按每个动态库声明的宿主及架构核对依赖，已支持的内置运行库沿用现有授权与签名流程。

# 2026-12-02｜插件 arm64e ABI 与 dyld

- 对照 Apple dyld-1125.5 和 dyld-1378 的 `getMainArchs`、`currentLoad`。支持指针认证的 iOS 设备为普通 arm64 进程采用 keys-off 加载表，允许当前用户态 ABI 的 arm64e 动态库。Seal 保留 Mach-O 完整 CPU 子类型，读取 XNU 的 `hw.optional.arm.FEAT_PAuth` 后才放行这一组合。旧版 arm64e 与内核 ABI 仍和当前用户态 ABI 区分。
- 对照 [Apple dyld 的进程架构选择](https://github.com/apple-oss-distributions/dyld/blob/fd8d0c4d52320ebf64db34f3cb280310d905c5ae/dyld/DyldProcessConfig.cpp#L799-L831)及 [动态库架构表](https://github.com/apple-oss-distributions/dyld/blob/fd8d0c4d52320ebf64db34f3cb280310d905c5ae/mach_o/GradedArchitectures.cpp#L158-L178)。

# 2026-12-02｜导入证书签名的安装与导出

- 沿用此前对照的 SideSign 独立签名输出能力，导出复用 Seal 的描述文件、代码签名和产物校验。Seal 的本机安装限定符合企业或限设备分发要求的产物，统一交由 iOS OTA 流程；Apple ID 续签继续走现有流程。

# 2026-12-02｜SideStore GrandSlam 登录修复

- 对照 SideStore 274b6bc，统一 `<macOS;` 标记。Seal 在 V3 注册与登录共享的入口处理，保留服务器提供的型号、版本和 User-Agent，不使用 SideStore 的固定机型覆盖。继续使用 Seal 的 ADI 身份戳判断并保留稳定设备标识。SRP HTTP 503 在解析正文前归类，-22410 只触发一次远程 ADI 重建。

# 2026-12-01｜混合架构 IPA 的插件清单

- 继续沿用 CodeSignKit 先签随包库再签主应用的顺序。原包与产物清单统一扫描受支持的 64 位架构，复用 Seal 的 Mach-O 依赖扫描。保留对实际签名产物的文件、引用及签名核验。
- 插件编辑沿用同一架构范围，组内逐个比对已识别的代码路径。原始动态库的移除还需要校验 Mach-O 的符号库序号以及剩余应用组件的依赖，批量编辑不能直接复用删除加载命令作为通用移除手段。

# 2026-12-01｜旧 Lockdown 文件与 Remote Pairing 握手

- 按项目内 idevice 的 ReadPairRecord 和 libusbmuxd 解析，识别含 PairRecordData 的旧记录。沿用本地 libimobiledevice 的按 UDID 定位配对记录行为，为只有记录名的完整旧文件补齐标识。
- 对照仓库 1.0.3 的 MinimuxerInstallChannel，恢复设备身份查询期间的动态端口重查和最后候选的原握手等待。保留当前多候选选路及设备身份校验。

# 2026-12-01｜付费证书签名版 Seal 自更新

- SideStore 的 RefreshAppOperation 使用当前签名身份申请并写入描述文件。Seal 的 Apple ID 续签保留此行为。付费证书签名版继续走已有的导入证书重签与覆盖安装路径，入口根据运行包的实际签名证书选择。

# 2026-11-30｜蜂窝定位候选与分步续签

- 沿用 SideStore 切网后刷新本机端点的流程。定位对多个候选进行配对身份核验，并保持原有回环限制。
- 分步蜂窝续签保持 SideStore 的在线申请及本机写入顺序。Seal 归类 Anisette 短时断网供现有阶段重试，保留已申请应用和待处理队列。

# 2026-11-30｜定位核验与后台续签网络恢复

- DVT 停止命令沿用上游单向消息。定位是否已恢复由 Core Location 的新回调确认。保留现有位置来源和精度校验，补齐回读超时与延迟回调。
- 对照本地 SideStore 的 `CellularRefreshManager` 和 `AnisetteProvider`。继续采用切网后刷新设备端点及复用现有 ADI 的服务器轮换。Seal 在同一后台批次的共享请求内重试一次 Anisette 短时网络故障。

# 2026-11-30｜本机同步桌面卸载

- 对照 AltStore 的 AppManager。沿用已注册 UTI 消失后的本机卸载核对，同时要求这个安装实例的标记曾经可读、当前运行的 Seal 标记仍可读。未经验证的旧记录沿用设备清单。

# 2026-11-30｜蜂窝切换后的设备重连

- 对照 SideStore 的 `CellularRefreshManager` 和 `RefreshAppOperation`，在蜂窝切换后刷新并核验本机设备端点，再写入描述文件。Seal 的蜂窝续签和安装采用相同的本机连接规则，继续使用已有的 RemotePairing、UDID 和产物核验。

# 2026-11-29｜JIT 的定向进程查询和完成确认

- 对照 pymobiledevice3 的 DVT ProcessControl，使用设备按 Bundle ID 查找运行中进程的请求。从启用链路移除应用和进程双枚举，JIT 管理列表仍独立使用设备清单。
- 对照 StikJIT 集成文档，调试完成以解除回执为准。内置与外部脚本继续调用已有引擎，由 Seal 记录关键回执类型并确认目标进程。

# 2026-11-29｜LiveContainer 外部 JIT 回跳

- 对照 LiveContainer 的 StikJIT 请求，标准启动可只传 Bundle ID 与脚本，现有进程调试请求也可传 PID。对照 StikJIT 集成指南，准备和解除附加结束后才进入目标应用。Seal 补齐 Bundle ID 对运行中主进程的只读查找，标准实例在调试调用返回成功后回跳。

# 2026-11-29｜整轮续签与安装证据

- 对照 SideStore 的 `RefreshAppOperation`，沿用同一签名身份，成功后更新记录。Seal 额外保留待写 UUID 来做设备回读，并把在线重试、离线重连和保留已有结果放在同一个用户触发的续签轮次内。
- 覆盖安装核验沿用现有设备清单和产物标记。读取不到安装前状态时按需要强证据处理，避免旧应用仍存在时把系统清单当成本轮成品。

# 2026-11-29｜蜂窝续签通道与分步恢复

- 对照本地 SideStore 的 `RefreshAppOperation`。延续原签名身份的描述文件续签。Seal 快捷指令分别处理 Apple 在线申请及离线设备写入，恢复沿用本次写入的路由，并复用原来逐份读回确认的机制。
- 识别本地 iDevice bridge 映射的 socket 错误码。设备写入重试避免重新签名或重新提交安装。Apple TLS 握手有限重试仍由系统做证书验证。

# 2026-11-28｜描述文件续签结果与清理

- 继续沿用 SideStore 的原证书与描述文件续签路径。Seal 在设备写入前也检查每个目标的有效期，以及可读取的已装签名身份；更新后的有效期取证书、主应用和各扩展的最早到期日。原包仍依赖现有签名权限，因此仅在签入权限得到新描述文件授权时继续。权限规则参考 [Apple TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)。
- 覆盖安装沿用现有产物标记机制核对本轮新包，避免仅凭相同 Bundle ID 把旧包当作新包。
- 延续本地 SideStore 的描述文件续签流程。Seal 对写入的描述文件逐份读回，只把结果用于确认描述文件更新。重新签名及覆盖安装使用同一应用原有的签名与安装流程。
- 普通维护与自替换后的清理都保留未过期或到期时间不明的描述文件。设备读回及本地记录均无法证明 iOS 启动旧包时会采用哪一份描述文件。

# 2026-11-27｜签名归档主应用识别

- 延续 idevice 按 IPA 内主应用 Info.plist 回读安装标识的规则。Seal 的导入、签名前解析与安装前检查共用路径定义，排除 macOS AppleDouble 与归档元数据，仍要求唯一主应用及完整签名包结构。
- 签名前解压剔除 macOS 附件，打包时也防止旧工作区缓存把 Payload 根级附件重新带入。已签名的主应用内容保持原样。

# 2026-11-26｜授权设备虚拟定位

- 2026-11-28：无 Wi-Fi 定位继续复用已授权 RemotePairing 的回环入口和现有 Bonjour 本机动态端口恢复策略，保留 DVT 写入、配对身份核对和 Core Location 真值验证。定位选择回环并控制恢复次数，原签名、安装和续签入口使用各自现有选路。
- 对照本地 idevice 的 DVT LocationSimulation 与 pymobiledevice3。复用 Seal 已授权的 Remote Pairing 连接，持续持有定位 DTX 会话，单点和路线送入同一入口。设置命令使用匹配请求的 DTX 回执。恢复命令按上游用单向消息，结果由 Core Location 的新鲜非模拟读数核对。
- 不把设备服务的回执当作定位成功。Core Location 必须返回对应的精确模拟坐标。路线每次写入均核对；后台续签不使用定位。真机上的服务可用性和系统交付间隔单列验收。

# Bundle ID 表情兼容性实验

- 本地 AltSign 的 `addAppID` 将 Bundle ID 原样提交给 Apple，保留 Apple 返回的注册错误。Seal 的 Apple ID 签名使用标准 ASCII 字符，证书签名在本地允许表情，继续让既有描述文件匹配、签名核验和 iOS 安装规则决定结果。

# 2026-11-26｜证书安装描述文件复原

- 对齐 AltSign 的包内描述文件读取和实际签名身份校验。复用 Seal 的 AppBundleSigningIdentityReader 及签名标记，限于系统已公开的应用包、配对设备可读描述文件和已校验的安装回执。

# 2026-11-26｜真实图标双服务与设备签名元数据

- 对照 pymobiledevice3 的 CoreDevice icon_service，图标应请求 com.apple.coredevice.iconservice，原 AppService 图标实现不是当前服务端点。使用项目现有 CoreDeviceServiceClient 包装，指定不允许占位，返回 PNG 后仍经 ImageIO 验证。SpringBoard 保持首选。
- InstallationProxy 原始清单已有元数据未向 Swift 传递。本次只透传团队和签名相关 Info 字段，继续使用 Seal 的签名标记解析、证书序列号匹配和安装回执；不会把文件服务支持 appDataContainer 推断为可读取 appBundle。
- 参考 https://github.com/doronz88/pymobiledevice3/blob/master/pymobiledevice3/remote/core_device/icon_service.py 。

# 2026-11-26｜配对读取桌面图标

- 使用随项目 idevice 的 SpringBoardServicesClient/get_icon_pngdata 及既有 RSD 连接和超时包装。对应 upstream libimobiledevice sbservices 的 getIconPNGData，提供真实设备图标。沿用 Seal 的恢复、持久化和通道租约，系统本机图标读取继续优先。RemotePairing 服务未开放时返回失败并保留既有内容。

# 2026-11-26｜离线设备端口探测

- 复用本地 Minimuxer 已有的 testDeviceConnection 非阻塞 BSD socket 探测，替换 Seal 外层的 NWConnection。候选选择与设备就绪使用同一种传输及动态端口，保持断蜂窝后的本机设备访问路径一致。未复制另一套 socket 实现。

# 2026-11-26｜蜂窝切换后的分步回环写入

- 延续 SideStore 的线上取描述文件、离线走本机设备通道。Seal 的蜂窝写入优先等待可达的回环，对已存在的回环仍允许核对动态配对端口。切换后的瞬时失败由下一条快捷指令动作接续一次，单步不重复跑完整诊断。设备身份和新描述文件由实际握手及读回确认。

# 2026-11-25｜锁屏快捷指令续签

- 对照 SideStore 的 `RefreshAllAppsIntent`。SideStore 超过约 27 秒会请求前台继续。Seal 的自动化沿用现有后台入口，在系统重新给执行机会时依据磁盘进度接续。
- 沿用 Seal 已有队列及设备读回。当前轮次通道重试先核对可能已写入的描述文件；重新运行时保留已核验成果，未核验项目重新向 Apple 申请。蜂窝快捷指令每个动作提交并核验一个应用。

# 2026-11-22｜找回应用与覆盖更新

## 2026-11-22｜Seal 桌面组件共享数据

- 2026-11-28：按 Apple Security 文档，App Group 名称和实际签名共同可访问的应用标识也可作为钥匙串访问组。Seal 仅在这些已有授权内写小组件签名摘要，服务名和 Bundle ID 单独隔离。

- 2026-11-28：证书签名的独立 Seal 实例也按目标 Bundle ID 匹配描述文件并配置小组件共享授权。运行中的 Seal 仍通过原自更新身份检查。

- 2026-11-28：SideStore 的 `WidgetDataManager` 在读写时重新解析共享目录，写入后请求 WidgetKit 刷新。Seal 同样重新询问系统容器访问权限，进程首次写入或从不可用恢复时刷新已有组件，即使数据内容未变。证书签名优先选两份描述文件都明确列出的具体组；实际读写继续由系统判定。

- 2026-11-27：按 Apple Keychain Access Groups 的授权范围，为 Seal 证书签名在两份描述文件共同授权时加入独立快照组。沿用 SideSign 逐目标过滤权限，只在两个实际签名中追加经授权的具体组，并保留原默认访问组。该组只用于小组件签名摘要。

- 2026-11-27：运行期复用项目现有 CodeSignKit Mach-O 读取，先取主 App 与扩展实际签入的 App Group，读取不可用时才从描述文件识别候选；仍由 iOS 容器接口判定可用性。证书签名复用按目标匹配描述文件的策略，为 Seal 的组件和隧道选同时被授权的组合。

- SideStore 的 `FetchProvisioningProfilesOperation.updateAppGroups` 从可执行文件 entitlement 读取请求，并按团队改写组名。待签名包在主程序与组件二进制写入仅含专用组的 ad-hoc 声明，与 Info.plist 同步。实际读写仍由 iOS 的 App Group 容器授权。

- 沿用项目现有 WidgetKit 扩展，以及 SideStore 先按团队解析 App Group、分配给 App ID、取描述文件和校验权限的路径。未签名更新包仅在 Seal 主包与其组件都声明了专用组时请求授权。
- 最终签名只使用描述文件明确授权的具体组。Seal 和扩展在系统授予共享容器后读写摘要，常规第三方应用签名沿用已有权限来源。


- 已安装身份沿用 AltSign/SideSign 使用描述文件与实际 Bundle ID 的校验口径。描述文件列的是可用证书，不用于猜测历史签名渠道。换 Bundle ID 视作新的应用记录，不走覆盖更新或接管已安装记录。

# 2026-11-22｜随包 Swift 运行库

- 本地上游 SideSign 将 dylib 当独立代码签名目标；Seal 沿用既有签名和路径归一化。应用直接引用的随包 Swift dylib 与用户可编辑插件分开对账，迁移到 Frameworks 不算丢失；产物确实少了库或引用则阻止安装。

# 2026-11-21｜LCSign 软件源和付费证书

- LCSign 1.2 (5) 静态分析显示来源解析、购买 URL、解锁状态分离，证书数据包括 P12、描述文件、绑定数量与不匹配状态。Seal 沿用其独立呈现思路，采购与网页兑换使用源公开入口。
- LCSign 的原生签名桥接调用 zsign；Seal 继续使用现有签名器及描述文件证书校验，解除权限展示与签名执行耦合。Apple 描述文件以实际描述文件及已签权限为界。
- LiveContainer 的 install URL 读取一个 url 值，且安装中会忽略其他请求。Seal 发送并读完后，在用户返回 Seal 时允许继续交接下一份。

# 2026-11-21｜安装、续签校验及目录缓存

- SideStore 在暂存后直接安装。Seal 将额外的 AFC 诊断移到找不到暂存包的分支，保留设备安装回执及安装确认。
- SideStore 写入描述文件成功后提交本地结果。Seal 保留对实际内容的读回，优先读取目标文件，核验齐全后结束。
- AltStore 和 SideStore 分开处理目录请求、解析及本地数据。Seal 优先显示本地快照，再核对目录新鲜度及设备授权。

# 2026-11-19｜配对与路由恢复

- SideStore 和 StikJIT 用 Bonjour 发现 RemotePairing 新端口并优先考虑本机服务。Seal 将本机服务端口用于回环候选，局域网 Bonjour 端点保留原地址和端口，核验后才记住隧道端口。Feather 的本机 OTA 独立于设备直装，Seal 已有对应回退。

# 2026-11-18｜设备页复用连接恢复

- **跟**：本地 SideStore 的 `MinimuxerWrapper.withRemotePairingRetry` 在设备连接操作报可重试错误时重查端口并重试。Seal 将安装通道已有的端口复查与备用路径重试复用于设备页检测，仍要求实际读取设备标识并核验安装服务。

# 2026-11-18｜付费证书多描述文件与 App Group

- 2026-11-28：新签 Seal 主程序默认使用导入证书的固定描述文件 Bundle ID，多套授权可选，通配描述文件仍按覆盖范围验证具体值。

- 2026-11-28：付费证书新签 Seal 保留 IPA 原始 Bundle ID。优先逐目标匹配描述文件，仅有一套固定 App ID 时沿用 1.0.3.329 真机已验证的兼容签法。运行时按实际签入的标识识别获授权的组件钥匙串组。

- **跟**：AltSign / SideSign 以目标 Bundle ID 对应的描述文件 entitlement 作为签名授权来源。Seal 的导入证书流程现在在多个有效候选描述文件中优先选择能覆盖更多 IPA 所声明 App Groups 的文件，再按精确 Bundle ID 与有效期排序；签名日志记录所请求及获授权数量。
- **不跟**：不把 IPA 中的 App Group 或私有 entitlement 无条件复制进签名。iOS App Group 需要由开发团队注册并由对应描述文件授权；私有平台权限也不能由普通免费/企业证书自行授予。
- **样本结论**：GestaltX 没有 Mach-O entitlement；Dopamine 请求平台/无沙盒/私有 MobileInstallation 等权限；FilzaJailed 请求私有文件系统权限并使用 `com.tigisoftware.sharedfiles`，但随包描述文件没有 `application-groups`。静态结果不能证明普通证书签名后这些特权行为可用。
- Apple 依据：[App Groups entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.application-groups)、[Inside Code Signing: Provisioning Profiles](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)。

# 2026-11-18｜Apple ID 签名的 App Groups

- **跟**：本地 AltStore / SideStore 的 `FetchProvisioningProfilesOperation` 只为 IPA 已声明的非空 App Groups 开启 App ID 能力、将组绑定到团队并从描述文件写入签名权限。Seal 的 Apple ID 签名路径已有相同处理：Mach-O entitlement 读取、按团队映射、Apple Portal 建组/分配、描述文件权限校验和签入。现补齐诊断日志，显示声明 App Group 的签名目标数及每个目标成功分配的组数。
- **不跟**：不向没有声明 App Groups 的普通 IPA 注入一个通用组。应用只有请求并使用具体组标识时才能访问该共享容器；给所有应用添加一个空用组没有功能收益，还会让不相关应用共享数据边界。
- **边界**：权限是否出现在最终 IPA 仍以 Apple 返回的描述文件和签后 entitlement 校验为准；若原 IPA 没声明组，日志显示 0，不代表签名遗漏。

# 2026-11-18｜Seal 自更新复用蜂窝安装接力

- Seal 自更新继续分开在线准备与设备安装。仅蜂窝时复用 Seal 已有快捷指令，由系统动作切换蜂窝。设备核验、单次安装提交和重启后的事务结算保持原有职责。

# 2026-11-18｜申请新描述文件时保留旧授权

- 本地 AltSign 的下载和删除是独立操作。Seal 继续向 Apple 请求并验证生成时间、身份及授权；不在申请路径主动删除已获取的描述文件。续签还须相对于现有记录延长到期时间，设备端完成读回后才确认成功。

# 2026-11-18｜Seal 自更新准备与设备连接分开

- 延续 SideStore 的在线签名和设备安装分工。Seal 自更新使用已验证配对记录准备 Apple ID 签名，或先核对现有分发包；设备身份在提交安装前确认，覆盖结果由新进程按持久事务结算。

# 2026-11-18｜减少签名、续签与 OTA 安装等待

- 延续 SideStore 的在线准备和设备写入分工。Seal 蜂窝续签分步内最多并行准备两项，保留既有日志、断点和串行读回核验；合并 WiFi 快路径重复探测。蜂窝安装保留快捷指令协议，用回调结束接力等待。Seal 专属的本机 OTA 使用有效本地 TLS 身份并后台更新，保留真实清单可达性与安装验收。

# 2026-11-18｜Wi-Fi 与蜂窝 Apple ID 签名、安装通道并行

- 沿用 SideStore 将 Apple 门户操作与本机设备操作分开的职责：已验证配对设备可提供签名所需 UDID，签名期间并行预热设备通道，签名包落盘后才提交安装。蜂窝仍走 Seal 自动续签接力，避免由应用内切换蜂窝状态。适用于免费 Apple ID 的新装和同包更新；续签、Seal 自更新、付费证书不改路由。

# 2026-11-18｜免费 Apple ID 更新签名与设备连接解耦

- 沿用 Seal 首装已签名后安装的事务设计，并对齐 SideStore 的签名前本机 Apple 操作与设备通道检查职责。把蜂窝先签名资格扩展到替换更新，保留更新基线记录、设备 UDID 授权和安装前设备核对。

# 2026-11-18｜蜂窝新装复用续签快捷指令的系统蜂窝开关

- 参考本地 SideStore 的通道就绪检查与现有蜂窝续签分步设计。Seal 在已签名包落盘后沿用原安装事务，由快捷指令在必要时切换蜂窝数据。保留现有现场设备校验，快捷指令仅回传接力与任务状态。续签网络分流沿用现有方案。

# 2026-11-18｜免费 Apple ID 首签与蜂窝设备连接分离

- 对照本地 SideStore `ensureMinimuxerReady()` 和 Seal 的蜂窝续签日志。续签的在线准备与设备写入可分开，但没有蜂窝首装实测。Seal 复用现有签名落盘和已签名包安装，限已验证配对的免费 ID 蜂窝首签，把真实设备检查推迟到提交安装前。保留应用内回退开关，不把续签快捷指令直接用于 IPA 传输。

# 2026-11-18｜设备服务就绪与配对拒绝分别呈现

- 对照本地 SideStore `MinimuxerWrapper.ensureMinimuxerReady()` 及现有 Seal 通道诊断。沿用 Seal 真实设备验证与路由恢复，设备页轻量 TCP 探测只显示端点可达，明确拒绝才更新配对凭据状态。不引入 VPN 品牌限制。

# 2026-11-16｜分步蜂窝续签的最终结果记录

- SideKite 2.1.9 的自动续签仍按 Begin/Next continuation/Finish 推进；流程结果在完成边界汇总。Seal 1.0.3.201 的设备日志显示同一续签事务里可先遇到短暂的隧道连接超时，再成功写入并读回三份描述文件。
- Seal 原先将每次 `Advance` 的瞬时通道错误写成完整续签失败轮，最终 Finish 又写成功轮，造成单次快捷指令显示“失败后成功”。改为瞬时通道错误只留步骤诊断，最终结果由 staged Finish 汇总；继续复用 Seal 的落盘续签材料和既有描述文件安装器。与 SideKite 一样只在事务结束时生成轮次结论，不引入新的网络或签名限制。
- 设备路由日志仍显示活动隧道偶发暂不可达；本项只修正结果语义，不代表隧道恢复问题已根治。尚未构建或真机验证。

# 2026-11-16｜SideKite 签名、回环与 Seal 199 对照

- Craft Anything 对 SideKite 2.1.5 原包的 Mach-O 检查确认 zsign 本地签名、嵌入描述文件验证、idevice 的 RSD / MobileInstallationProxy、AFC 和 misagent 相关线索（`ev_bd0349072aac8607e3df0d597f3a8b4215385d367834c5c33b8d7a2c18995887`）。各服务的精确调用顺序和 2.1.9 的签名器版本尚未核实。
- 2.1.9 回环扩展引用 `10.7.0.1`（`ev_49ac53df62e2e95ee1575e4812ba2645691fe6fa7e7cc52c604bc2c55c18b691`）。本轮重新解析自动模板已提取的二进制 plist（`ev_95893db5c9b28253335da6562b44c89c1142c1421f0515ff3919917945e55bcd`），确认 Begin/Next/Finish 按 continuation 推进，网络状态变化才切换蜂窝，完成或循环兜底先开蜂窝再 Finish。内部每步粒度与断线后的重建策略未知。
- Seal 199 仍由一次 App Intent 准备整批描述文件、进程内存传递凭据，再用一次 App Intent 写完整批。198 的 14:03 和 14:07 真机无 Wi-Fi 各确认三项写入读回，14:04、14:06、14:09 停在准备阶段，未确认中止原因。拟议演进方向是可接续的短步骤、持久化必要进度、按设备读回幂等确认，以及独立的蜂窝恢复步骤。先用 199 真机分阶段日志验证瓶颈。

# 2026-11-16｜SideKite 蜂窝切换与回环隧道复核

- 使用 Craft Anything 检查 SideKite 2.1.9，证据 ev_24f1e1ba735a05113e5cb9ccb5d40dd7e1a170fd620cd1ec8feba265b8406eed。二进制标识包含蜂窝观测、路径稳定、切换和恢复等待。
- 验证并解包随附签名快捷指令。暂停／恢复各为单个系统蜂窝开关；自动工作流根据 Begin/Next 返回值设置蜂窝，完成及循环兜底先恢复蜂窝，再 Finish。三份指令都没有在蜂窝切换后关闭或启动 VPN。
- Seal 1.0.3.195 在 12:31:35 可达回环对端，12:32:51 的重连版指令取得 Apple 新描述文件，但写入时系统无活动 utun，随后返回 SEAL-INSTALL-701。Seal 写入动作已执行；日志不能证明第三方 VPN 开启动作的实际结果。

# 2026-11-16｜Seal 蜂窝描述文件续签

在 iOS「快捷指令」依次添加 Seal 的「准备蜂窝续签」、系统的「设定蜂窝数据」设为关闭、Seal 的「写入蜂窝续签」（输入第一步输出的续签凭据）、系统的「设定蜂窝数据」设为开启，以及「显示结果」（输入第三步结果）。保留回环 VPN，准备时蜂窝数据需已开启。准备失败会停止指令，未开始切换。写入失败作为文字结果返回，以便后续动作仍然恢复蜂窝。若系统或用户中断整个快捷指令，通过设置或单独恢复快捷指令开启蜂窝数据。准备结果存在进程内且十分钟内有效，进程被终止后需重新准备。

蜂窝流程只处理可原位更新描述文件的 Apple ID 应用。联网准备使用已配对设备的记录，实际写入仍以设备重新握手及描述文件读回为准。

# 2026-11-16｜SideKite 2.1.9 蜂窝续签工作流

- 证据：主程序 Craft Anything `ev_39d231ef90ce88a967b7de525a5db01b67526f3a2ae601ded1f4ffdcd2a89713`、续签符号 `ev_5bf12ea63bf2a2b8f4f1aa97d93604791419b834dbfea68c8889abaacced2398`、回环扩展 `ev_49ac53df62e2e95ee1575e4812ba2645691fe6fa7e7cc52c604bc2c55c18b691`，以及 IPA 内英文 `AppleIDAutomation.strings`、`Localizable.strings` 和快捷指令资源列表。
- Wi-Fi 执行普通续签。蜂窝分支要求回环 VPN，前台模式使用显式关／开蜂窝快捷指令，后台模式由 Check Renewal Network 分流，Begin 返回 Step，按 Step.Cellular Enabled 设置蜂窝，携带 Continuation 反复调用 Next；Finished 或达到循环上限时先恢复蜂窝，再 Finish。取消或被 iOS 中断可能需要通过恢复指令或设置重新开启蜂窝；重开应用会检查恢复记录。
- 蜂窝分支只更新现有描述文件，完整重装按产品文案需要 Wi-Fi。联网准备新描述文件和断流后的设备写入属于从二进制符号和用户说明归纳的流程，内部写入及读回的精确时序仍待真机确认。随包快捷指令为 AEA 签名资源，其动作负载已在本页后续复核解包验证。

# 2026-11-15｜导入证书的多描述文件与 IPA 导出

SideSign CLI 将签名和输出 IPA 单独执行；在 Seal 中沿用现有签名器增加只签名并导出入口，复用解包、目标描述文件匹配和产物校验。导出无需配对设备，不改已安装应用记录，也不因固定 Bundle ID 已被本机其他应用使用而停止生成文件。安装路径保留冲突和设备授权校验。同一 P12 重新导入时按描述文件 UUID 合并有效授权，另支持从证书菜单只补充描述文件。用户可选多个固定标识，或在通配授权内编辑。Bundle ID 从描述文件声明的 App ID 前缀中解析，允许它与 Team ID 不同。ZIP 导入只读取 P12 和描述文件，不从文本自动填密码。备份用 AltSign 现有的密码加密接口重建 P12，随已导入的描述文件打包；单份描述文件允许查看和删除。

# 2026-11-15 导入 P12 进行本机签名

对照本地 SideSign 的 CLI 签名入口（`upstream/SideSign/CLI/CommandHandler.swift`），以独立证书与描述文件作为本机签名材料。参考 Feather 的 P12、密码与描述文件导入顺序。Seal 沿用已有 AltSign 解析器、SideSign 签名器、`SigningWorkspace` 和待安装快照。与 SideSign 默认的首份描述文件回退不同，导入证书路径逐一为主应用和扩展指定经校验的描述文件，保留精确匹配优先于通配匹配的规则。设备范围按描述文件判断，企业全设备标记随签名目标保存。已安装包手动重签时校验团队和应用身份；这条路径不加入 Apple ID 的批量续签。

# 2026-11-15 JIT 取消时的设备会话租约

对照本地 SideStore `TaskChainSerializer`：它串行化可取消的 Swift async 任务，但不能中断正在执行的同步设备 FFI。Seal 的 JIT FFI 由 `BlockingCall.bounded` 托管，并在回调前持有 `NativeDeviceCallLease`；取消应立即结束 UI 操作租约，但不能释放仍在使用中的设备会话租约。现按 Seal 的两类租约语义分开释放，并用操作 ID 防止迟到回调清掉下一轮 JIT 的取消入口。不复制 SideStore 的任务链序列器来包住当前同步 FFI，也不强制延长界面抽屉生命周期。需真机验证取消后重置配对会等待原生调用结束。

# 2026-11-11 VPN 切换后旧通道缓存仍显示就绪

SideStore 操作前调用一次 `ensureMinimuxerReady()`；Seal 的 `start()` 还会按隧道端点发现设备、核对配对 UDID 和 installation service。代码审查发现 Seal 原先只以 NWPath 的 utun 索引/网络属性作为变化信号，VPN 客户端更换后若接口标识没变，旧 UDID/RSD 通道缓存仍可能被复用；签名进度又从全局 `signingChannelStatus` 显示“回环隧道已就绪”，这个状态不属于当前操作。Seal 现在将活动 utun 名称、本机 IPv4、掩码和 peer 纳入通道缓存签名，下一次 `start()` 发现路由变化时作废旧缓存、重新发现当前隧道；缓存保存启动完成后的实际路由快照。隧道地址探测只测试当前配对模式使用的服务端口，避免用某个 IP 上无关的开放端口误判设备可达。诊断日志记录本次选中的直连/隧道地址、端口、接口摘要及失败后切换的路径；单签的完整 `start()` 返回后不再马上重复调用相同 readiness FFI，批量预检路径仍做逐项复核。进度在当前操作真正离开 `.waitingForChannel` 前保持“正在连接设备隧道”，不再拿全局旧状态显示已就绪。未改安装前掉线复核。

# 2026-11-11 后台保活改为任务期间按需运行

空闲启动 Seal 时常驻播放静音音频，会持续占用后台运行时间并增加耗电；快捷指令结束也可能因进程曾在前台打开而不停止。对照 SideStore `BackgroundServiceManager`，保活服务应由明确的启用/停止状态管理，不必随应用启动常驻。Seal 改为：签名/安装/续签任务活动且应用进入后台时启动；回到前台或所有相关任务结算时停止。签名任务状态与操作租约共同作为活动判据，批量续签的队列间隙由批次任务状态覆盖。空闲后台不监听网络路径；回到前台后继续监听并预热，快捷指令冷启动则由 admission 状态启动保活。保留音频中断、音频路由变化和媒体服务重置后的自愈。未改变签名/续签算法；耗电和后台续签的设备表现仍需真机确认。

# 2026-11-09 JIT 设备清单与脚本错误处理

Seal 1.0.3.94 的手机日志把 CoreDevice 错误 108 解码为 `Expected to find key requireContainerAccess`；应用清单请求缺少 iOS 26 起要求的 `requireContainerAccess`、`includeAppGroupIdentifiers` 和 `includeContainerPaths`。另一个 iOS 26 兼容点是：RSD 若公布 `streamapplist`，必须走带 side channel 的流式接口；旧 `listapps` 可能不返回。Seal 按当前 RSD feature 列表选流式或旧式接口，三个参数显式设为 false，并按 629.3 / DDI protocol 2 构造流式请求。协议形状对照 [pymobiledevice3 AppService](https://github.com/doronz88/pymobiledevice3/blob/master/pymobiledevice3/remote/core_device/app_service.py) 和 [CoreDevice streaming 实现](https://github.com/doronz88/pymobiledevice3/blob/master/pymobiledevice3/remote/core_device/core_device_service.py)；这只是公开协议参考，不是 Seal 的直接依赖。

MeloNX 日志停在“脚本报告错误”后持续处理调试信号并最终等满 120 秒。StikJIT 通用脚本原先捕获目标 App 注入脚本错误后只记录，不把失败抛回执行器，因此目标仍被挂在调试态，Seal 只能超时。现在让脚本错误和必要寄存器解析失败立即终止，并将错误详情传给 Seal 日志；JIT 调用使用的 ProcessControl PID 解析则复用项目已有的字符串 PID / NSError 解析实现。StikJIT 脚本调用方式参照其 [Integration Guide](https://github.com/StikDebug/StikJIT/blob/main/INTEGRATION.md)。需真机确认各系统版本的 streamapplist 响应、MeloNX 目标脚本和 JIT 实际结果。

# 2026-11-08 修正内存能力请求的上游对齐

1.0.3.77 手机日志显示新增内存能力请求失败，但原错误缺少响应阶段和 HTTP 状态，不能判断具体服务端拒绝原因。此前为保留能力集合而增加的 GET bundleIds/{id}/bundleIdCapabilities 前置调用并不存在于参考实现；Developer Services 的私有接口不能直接套用公共 REST 关系端点。现按 AltSign b2c8861793 与 hugeBlack/GetMoreRam / StosSign AppleAPI.updateAppID 的方式直接 PATCH 指定现代能力；不经旧版 updateAppId 提交内存 feature。保留 profile 与 Mach-O 实际权限核验，失败停止安装。新增 HTTP 状态诊断，并保留内存失败的专属错误和恢复提示。尚需真机验证新请求结果。

# 2026-11-08 内存能力实现

对齐 AltSign b2c8861793 的独立 v1 能力更新；先读取 capability relationships 保留原有能力和 settings，再开启内存权限。读取不完整则停止。显式配置进入门户授权、profile 请求集和 SideSign 主程序权限覆盖，签后重新读取实际 Mach-O 核验。请求值与最近一次成功安装的主 App 设置不一致时，完整签名安装一次；值相同的后续续签继续使用 profile-only，不因偏好键存在而重装。模式随待安装快照暂存，安装确认后写回应用记录和 Core Data。旧记录的显式设置首次完整签名用于建立已应用基准。默认跟随原 IPA，不改变其他权限。

# 2026-11-08 提高内存限制能力调研

GetMoreRam 的 AppIDViewModel 通过 Apple 的 Bundle ID capability 配置启用 `INCREASED_MEMORY_LIMIT`；不能把该 entitlement 作为旧版 updateAppId 的 feature 参数提交，项目历史真机记录中这样做触发 Apple 3001。Seal 当前 AltSign feature 映射会过滤该权限，SideSign 也会去除 IPA 未声明的权限。实现用户开关必须同时贯通能力接口、保留现有能力的合并、新描述文件核验、最终签名权限核验，以及续签和重试路径；禁止只展示开关或把设备调试 disable_memory_limit 的调用结果当作签名授权。尚未实现该能力，待设备与账号验证。

对照 AltSign 上游提交 b2c8861793：现代 capability 走独立的 Bundle ID v1 PATCH，不混入旧版 features；不能将 SideStore 未合并方案中能力设置失败后继续签名的做法视为权限启用成功。导入端现有 `.xcent` 扫描也不足以证明主二进制实际 entitlement，应以可验证的 Mach-O 签名为准。

# 2026-11-07 覆盖导入身份与成功结果发布

沿用既有 ImportReplacementPolicy 的原始 ID/实际安装 ID 双轨及 SideStore 式保持安装身份的原则。手机日志暴露旧包重复追加团队后缀；只对已记录团队与 mapped→original 关系可验证的唯一目标恢复匹配，不重写实际安装 ID，不以名称或版本猜测身份。成功安装的数据库写回继续由 SigningCoordinator 核验后提交；界面立即接受该结果，不等账号读取和维护结束。

# 2026-11-07 原生线程栈与 provider 模式缓存

本地 RustBridge 应用清单入口已使用 8 MiB Rust 线程，但 lookup_app 和 install_provisioning_profile 尚直接在 Swift cooperative 线程执行 Tokio block_on，真机 21:38 两次栈溢出确认漏网。Seal 在共用 BlockingCall 中对同步 FFI 使用 8 MiB Thread，保留现有有界等待和迟到完成保护。Minimuxer 的 Provision/JIT/Install 缓存同时记录 Muxer.isrppairing，初始化前选到 LockDown 的实例在 RemotePairing 启动后不再被复用；同模式仍保留 Install 实例。此处修复 Seal 执行环境和本地 provider 缓存，与 Apple 门户续签规则无关。

# 2026-11-07 设备描述文件与清单查询的内外层截止时间

对照本地 Minimuxer/RustBridge 的 `with_rsd_service_timeout`：RSD 服务连接与 CopyAll/应用清单查询在 Rust 内部以 20 秒取消。Seal 的 misagent 预热只等 8 秒、描述文件与 InstallationProxy 查询只等 15 秒，早于底层截止，留下仍占用闸门的同步 FFI。统一这些 Swift 等待为 25 秒，保留晚到完成释放租约的保护；注入及注入后的核验已有 30 秒预算，继续保留。SideStore 的续签主流程不依赖额外设备清单枚举；本次不增加枚举或 Apple 请求，只修复 Seal 自有外层期限，并记录 CopyAll/解析的真实错误。已完成的服务失败仍交由既有预热重建和续签重试恢复，原生调用未返回时绝不并发重试。前台 JIT 的 CopyAll 明确返回传输错误时，仅在取得排他重置租约后恢复一次 RSD；其他设备操作忙时跳过该恢复，避免打断上传/安装会话。

# 2026-11-07 iLoader Anisette 服务与 Seal 续签路径

iLoader 2.4.1 的 `Settings.tsx` 把 `mac-ani.jkcoxson.com` 设为默认，并启用 `ani.iloader.app`、`new.ani.sidestore.io`、`ani3.stikstore.app` 三个后备；源码把 `ani.jkcoxson.com` / `ani2.stikstore.app` 标为不稳定且不支持短信 2FA。Seal 采用相同四台服务和顺序，保留当前 Apple 验证所需的远程 ADI，不混用其他提供方的本地身份。

Seal 的后台续签会在同一批次共享服务器探测结果，但首轮必须先试当前首选；上次成功服务器只能排在首选之后。每台服务的 `client_info` 与 `get_headers` 请求最多 10 秒，四台总预算 90 秒。若服务返回了身份但与 ADI 身份戳不匹配，或返回可恢复的 ADI 失效错误，则作废旧远程 ADI 并走既有 provisioning；纯网络超时不重复启动 provisioning。日志和失败状态仍由现有 `AnisetteAllServersNetworkFailure` 归因。

# 2026-11-07 续签操作级恢复

沿用 SideStore 的设备操作级重试和 SideInstaller 的签完后安装前重新确认连接。Seal 继续以描述文件快路径为主，连接代内合并恢复，复探同端口的 LocalDevVPN 路由。描述文件原生调用完成后才可重置连接，恢复后的材料仍由设备逐份读回核验。

# 2026-11-06 待安装 IPA 插件编辑

对照 SideStore 的重签流程及 Feather 的 dylib/deb 选文件入口。Seal 沿用已有待安装 IPA 原子编辑和 CodeSignKit 递归签名。DEB 的动态库和资源按组保存在包内，移除按组检查其加载引用与其他组件依赖。

签名后插件清单必须从最终 IPA 核对并随安装快照提交；Seal 将根目录 dylib 归一化至 `Frameworks/` 时会改写为 `@rpath`，清单识别与移除依赖检查需要识别该引用。安装成功后由 pending 快照原子转正为已安装记录，旧记录缺清单时才从本机 IPA 回填。此元数据只描述包内可管理插件，不表示支持依赖越狱运行时的系统级 tweak。

# 2026-11-06 Ad Hoc 与企业分发区分

按 Apple 描述文件语义区分 ProvisionsAllDevices 的企业分发与使用分发证书且绑定设备的 Ad Hoc 分发。两类均由 Seal 的自身签名资格分流，继续使用既有 SideStore 风格的续签编排。

# 2026-11-06 企业签名回归修复

沿用 SideStore 文档选择器代理和就地打开模式。每次选择直接交回 URL，由 Seal 现有安全作用域与文件协调代码落入导入暂存。企业签名识别同时用于 Seal 自续签、详情及免费签名预检。

# 2026-11-06 企业签名版导入与续签资格

对照 SideStore `Utils/importexport/ImportExport.swift` 的 UIDocumentPickerViewController delegate 入口。Seal 使用副本模式，交给原有 IPA 暂存与验证。企业签名资格在 Seal 共用的续签规划中识别，当前运行包的 In-House 描述文件决定自身是否纳入。

# 2026-11-06 LocalDevVPN 按需连接与失败缓存

沿用 SideStore `MinimuxerWrapper.withRemotePairingRetry` 的端口重发现。Seal 额外在端口未变化时有限次复探 TCP，覆盖外部 VPN 已触发按需连接但路由尚未就绪的窗口。设备配对和安装会话仍由现有生命周期管理。

# 2026-11-06 快捷指令续签的描述文件服务恢复

对照 SideStore `MinimuxerWrapper.withRemotePairingRetry` 在设备操作层恢复连接并重试原操作的做法。Seal 在 Apple 返回描述文件后以设备端写入前的探测为准，继续使用本次材料。沿用 Seal 的原生调用租约、超时后会话重建和写入后逐份读回。

# 已安装 IPA 缓存回收

对齐 SideStore 安装结束后移除签名成品的做法。Seal 在设备核验通过、记录落库且空闲后，回收第三方应用的 Signed.ipa，保留 Original.ipa、签名身份和已安装插件记录。待安装、失败或未确认的产物仍可用于重试。Seal 自身的签名包保留给自更新和续签身份兜底。

# 2026-11-05 续签连接重置恢复

沿用 SideStore `MinimuxerWrapper` 的远程配对端口发现和失败后重试思路，以及本仓 RustBridge 的 RSD 缓存失效接口。Seal 的设备标识查询可能在 RSD 服务已打开后收到 TCP reset，补一条诊断轮内的会话恢复。仅失效传输缓存，保留已验证的配对身份。快捷指令前置检查和批量检查共享现有单飞与失败窗口。

# 2026-11-05 Seal 快续签 App Groups 恢复

对照 SideStore `FetchProvisioningProfilesOperation` 及 SideSign `DeveloperPortal/AppGroups`，沿用先设置 App Groups 能力、再分配已有组、最后取描述文件的顺序。Seal 的 profile-only 快路径有已安装目标的权限记录，仅对 Seal 自身在新描述文件缺组时恢复同团队原组；App ID 缺失回退同样沿用原组，避免从未签名 IPA 的空权限推断。既有权限值不一致时维持原校验，不覆盖该场景的绑定。

# 2026-11-04 批量续签排除待导入记录

对照 SideStore `BackgroundRefreshAppsOperation`：先筛选批量对象，再统一交给续签管线；上游没有 Seal 的 `needsIPAImport` 恢复记录标记。按用户本次要求，Seal 在共用 `RefreshPlanner.makeQueue` 中排除已安装列表标为“待导入 IPA”的记录，不加入执行队列、待处理计数或结果总数。导入补齐后自然恢复资格。缺账号等其他可管理记录仍保留原有 requiresAction；单项 profile-only 的身份准入、描述文件更新与设备验证保持原样。

# 2026-11-03 分享 IPA 携带用户编辑

对照 SideStore `ExportResignedIpaOperation`：导出的是已修改的应用工作副本，不应直接把原始 IPA 当成编辑后的产物。Seal 待安装分享不要求签名，独立生成编辑副本，复用 SigningWorkspace 的名称/本地化名称及图标写入方法、归档路径校验和 ZIPFoundation 流式归档；仅同步用户指定的 Bundle ID 及其扩展/Watch/Clip 关联标识，不调用完整签名准备、不追加 Team 后缀、不删除组件，保留 Payload 外文件。无编辑时直接复制原包，避免无意义重压缩。

# 2026-10-29 Seal 自签钥匙串访问组延续

对照 SideSign `AppBundleSigner.prepare`：上游从描述文件授权模板起步，有原包声明时会改写其 Team 前缀；它不知道 Seal 当前运行包的钥匙串身份。Seal 自签自身时沿用运行主程序 Mach-O 的真实访问组；描述文件不能授权该组就报错，不生成一个看似成功但可能读不到旧数据的更新包。安装前核对候选包实际访问身份，避免签名器静默改组；第三方 IPA 不受影响。Apple 钥匙串查询默认搜索应用可访问的全部组，故此检查考虑当前默认组与旧组的可访问性，而不是盲目比较原始 entitlements 数组；Team 与 Bundle ID 原有检查仍保留。

# 2026-10-30 多账号续签记录和本机私钥状态

SideStore 的续签依赖应用已安装签名身份及其目标 Bundle ID，不把「本机是否保存可用于重新签名的 P12 私钥」等同于 Apple 账号验证。Seal 对同 Team 的旧记录按已提交主签名目标恢复 Team；续签成功并读回描述文件后持久化本轮实际账号 UUID。详情页和操作抽屉显示解析出的续签账号，并将本机私钥状态标为已保存、未保存或未知；未知不阻断 profile-only 续签，也不误报 Apple ID 待验证。

# 2026-10-28 描述文件服务诊断与任务生命周期
保持 SideStore 风格设备通道复用及独立 profile 安装验证；Seal 并行预热在 Portal 失败时取消等待，已经开始的非可取消设备调用仍持有互斥租约直至结束。新增预热和维护耗时日志，不改变超时与描述文件校验。

# 2026-10-28 签名前证书预清理

对照本项目与 SideStore 的先复用或申请证书、配额失败后处理顺序：不在正常签名前先扫描设备并撤销孤儿证书。原有活动证书核验、证书申请及失败回退不变；轮换风险和真机验收仍须单独确认。

# 2026-10-28 手表占位资料标识

对照 Apple 更换 Bundle ID 指引，WKCompanionAppBundleIdentifier 与 WKAppBundleIdentifier 随主应用身份同步；仅在已检查不含可执行代码的 WatchPlaceholder 处理，真实 Watch 仍维持现有保护。安装系统明确拒绝关联错误时不重传，避免丢失首因。

# 2026-10-28 加密 Watch 配套组件

Seal 的 SideSign 路径目前没有完整 Watch 描述文件和重签支持；不解除加密。按用户选择，仅完整签名的工作副本删除确认包含加密代码的 Watch 配套 app，未确认的 Watch 和 App Clip 继续拒绝，profile-only 续签不改目标集合。原始 IPA 不变。

# 2026-10-28 空 App Groups 的权限校验

实机日志中的 IPA 含 `com.apple.security.application-groups` 空数组，Apple 描述文件不含该键。SideSign 以描述文件的实授权限为签名权限起点；Seal 原先仍把 IPA 空数组视为需要授权的权限，造成 401。签名前在权限读取、门户过滤和签后检查均按空数组不申请组处理；签名器在 IPA 声明空组时也不继承描述文件中旧的组。非空组仍严格验证和映射。

# 2026-10-28 登录兼容试验修订

1.0.1 构建 32 的受影响账号日志显示 -23782 后兼容重试出现 503，无法仅凭此归因。对照 iPASide 1.2.12 源码，其保留 MacBookPro13,3 机型并成对使用 macOS 13.6.7/22G720 和 akd CFNetwork/1410.1 Darwin/22.6.0；Seal 构建 33 仅将特定错误后的兼容候选替换为此组合，并增加匿名尝试日志。上游未验证受影响账号完整登录，Seal 的登录、2FA 和后续签名效果同样待实机验证。

# 2026-10-28 登录兼容补充

Apple 返回 -23782 时，iPASide 1.2.12 对旧版 Mac 身份进行一次较新身份重试；其公开说明仅验证到初始请求，尚未验证受影响账号的完整登录。Seal 采用限定错误码的重试，不重置已有身份或改动正常账号；采用既有 SideStore 服务器声明的 macOS 13.1 身份与 User-Agent。后续门户和签名仍需真机验证。

# 上游对齐（Seal 是二开，必须跟上游）


## 2026-11-06 已签新版 IPA 的覆盖身份

SideStore 的 `InstallAppOperation` 分别记录应用原始身份与实际签名 Bundle ID。Seal 沿用实际安装身份做冲突判定；对于本地 IPA，只用可信的已安装 Team 标准后缀关联重签包，或复用设备恢复记录的已知安装 ID。命中后仍需确认覆盖，并在提交时复核目标记录。

## 2026-10-29 自更新的数据访问身份

Apple `kSecAttrAccessGroup` 文档规定：未指定组时写入默认组；读取会搜索 App 可访问的全部组。`TN3125` 规定描述文件中的 `Team.*` 是授权模板，实际二进制签名应使用具体组。Seal 保持 SideSign 的其他应用签名流程，仅为 Seal 自更新沿用当前运行包的默认组；描述文件不授权该组时不静默改组签名。安装前再读取候选 IPA 的实际签名访问身份，避免覆盖后账号和证书不可见。数据库打不开时保留旧 SQLite，交由启动错误提示，避免建立空库造成“数据清空”的假象。


- 建立：2026-09-19
- 依据：`AGENTS.md` 第 1 节「改动前自查清单」**第 5 条** ——
  「上游是否已有 —— Seal/AltStore/SideStore/jas/zsign 已有等价实现则**优先对齐/复用**，不自造轮子」
- 起因：用户指出「**seal 就是二开上游的，当然需要上游已经实现的方法**」✓

---

## 一、上游是谁（用户 2026-09-19 明确）

**上游 = AltStore + SideStore** ✓

两者的关系：**SideStore 是 AltStore 的 fork**，官方描述是
> *"SideStore is a fork of AltStore that doesn't require an AltServer."*（AGPL-3.0，6.5k stars）

**⇒ 这句话和 Seal 的定位一字不差** ✓（设备内签名 + LocalDevVPN，不需要电脑）
⇒ **SideStore 是更近的上游**，它的做法比 AltStore 更有参考价值 ✓

### 补充：另外两类「上游」

| 上游 | 关系 | 处置 |
|---|---|---|
| **`rileytestut/AltSign`** | **SwiftPM 依赖**（`ALTAppleAPI` / `ALTTeam` / `ALTCertificate`） | 跟版本号 + 对照**用法** ✓（Seal 实际用的是 `SideStore/AltSign`，见第三节） |

---

## 二、为什么不能靠 `git merge upstream`

Seal 的 git 历史**被重建过** ✗：全部 659 个提交都是同一个作者（`Seal Developer`），
**历史里没有上游的任何提交** ⇒ 与上游**没有共同祖先** ⇒ `git merge` / `git rebase` **不可用** ✗。

⇒ **只能做「语义对照」**：把上游的关键文件拉下来读，
对照的是**做法**而不是文本（语言/结构/框架都不同，文本 diff 没有意义 ✗）。

---

## 三、依赖层的上游（`project.yml` 指向的用户 fork，均为**未改动镜像** ✓）

| Seal 的依赖 | 用户 fork | **真正的上游** | 版本 |
|---|---|---|---|
| `AltSign`（`project.yml:17`） | `sunuannian1/AltSign` | **`SideStore/AltSign`** | `35b68f1a…`（2026-08-26） |
| `AnisetteKit`（`project.yml:20`） | `sunuannian1/AnisetteKit` | **`mahee96/AnisetteKit`** | `db8b4102…`（2026-09-18） |

### 🔴 `AnisetteKit` 的接口契约（2026-09-19 实测）

```swift
public protocol AnisetteDataProvider: Sendable {
    func getAnisetteHeaders(libDir:provisioningDir:identifier:adiPb:) throws -> AnisetteDataResponse
}
```

**⇒ 「调一次产生一份新 headers」，库里没有任何会话/缓存概念** ✓
⇒ **⇒ 把 anisette 存进会话复用**就是**调用方的错** ✗（1100 根因最硬的证据 ✓）。

⚠️ **注意**：Seal 的 `Seal/Infrastructure/Accounts/AnisetteClient.swift` 与
`AnisetteDataProvider.swift` **与上游同名但角色不同** ✗ ——
Seal 的是**自己的 wrapper**（`struct AnisetteV3Client: AnisetteEnvironmentManaging`），
上游的是**库本身** ⇒ **同名不代表同角色，别按名字配对** ✓。

---

## 四、对照台账（**改签名/续签链路前先查这里**）

> 规矩：**对照过就记一条** —— 免得同一个问题重复查 ✓。
> 结论分两种：**「跟」（上游更对 ✓）** 与 **「不跟」（Seal 已更好 / 上游没有 ✓）**。

| 日期 | 对照对象 | Seal 侧 | 上游做法 | 结论 |
|---|---|---|---|---|
| **2026-11-24** | **完整重签每次全价解压（准备应用慢，用户要求根治）** | `SigningWorkspace.prepare` 每次完整签名都全量流式解压（真机：RDR 2.88 GB 解压 67 秒），同一源 IPA 重签（续签回落/安装失败重试/换目标 ID）结果完全相同。 | AltStore/SideStore 每次签名从 tmp 解压、用完即删，**没有任何解压缓存**；上游连会话核验缓存概念都没有。 | **不跟（上游没有 ⇒ 自研）**：新增 `SigningWorkspaceCache`（LRU-1 槽位，Caches/Seal/SigningWorkspaceCache）。key = 源 IPA 流式 SHA256；只缓存**未做任何签名改写**的原始树，签名相关改写（bundle ID/显示名/图标/安装标记）永远在本次工作区现做 ⇒ 判据与直解一致；APFS 同卷 `copyItem` 走 clonefile（CoW）恢复秒级且签名改写不污染原件；manifest 在槽位外避免被打进 IPA；坏包不入槽（主应用结构校验后入槽）；空间闸门 = 树体积+2GB；`layoutOnly` 不经过；任何失败静默回落全量解压，不影响签名正确性。 |
| **2026-11-24** | **签名前会话核验逐次实时（连续签名慢，用户要求全程无感）** | 每次 `ensureCurrentSession` 都实时 `fetchTeams(bypassCache: true)` 且结果不缓存（单飞只合并并发）；连续签 N 个 App 就打 N 次团队接口（每次 1–10 秒）。 | SideStore `AuthManager.getAuthenticatedSession()` 每次现取 anisette 构建会话，没有跨操作的「签名前强制实时验会话」闸门；上游本无此缓存概念。 | **修订 2026-10-22 行中「会话验证的实时请求不省」一条**：核验成功快照按「账号+Team+凭据指纹」TTL 缓存 10 分钟（`isSessionValidationFresh` 纯函数可单测）；快照 authToken 与传入凭据不一致（重新登录换 token）自动失效；任何门户请求撞 1100 即整份作废（`withSessionRecovery` 重试判定处），由既有恢复路径真实重验；撤销决策的最新证书清单等其余实时要求不变。 |
| **2026-11-11** | **更新 Seal 时自定义图标没有进入桌面安装包** | 自更新签名路径因 Seal 的深色/着色 AppIcon 资源而无条件丢弃 `preferredIconRelativePath`；图标只保存到 Seal 本地记录，签出的 IPA 仍是原图。 | SideStore 将用户图标作为签名流水线中的 `UserCustomizationOperation` / `ChangeAppIconOperation` 处理；用户明确设置的图标随实际安装包应用。 | **跟“用户自定义图标进入签名包”**：有显式自定义图标时，Seal 重签也将其写入 IPA 的主图标文件和 `Info.plist`；未设置时不碰 IPA，保留 Seal 原有 AppIcon 深色/着色资源。 |
| **2026-11-11** | **大型 IPA 签名被 Jetsam 内存终止** | iPhone Jetsam 记录确认 Seal 以 `per-process-limit` 退出；CodeResources 使用全文件 mmap 并发双哈希，ZIP64 打包回退逐条重写中央目录。 | SideStore/CodeSignKit 的资源哈希同样整文件 `.alwaysMapped`，未提供大资源文件的有界并发/分块哈希方案；ZIPFoundation 支持 ZIP64 和分块读写，但每次 `addEntry` 会读取并重写已有中央目录。 | **不照搬大文件哈希做法**：Seal 改为双文件并发、每文件 1 MiB 分块增量 SHA-1/SHA-256，保持哈希字节一致；ZIP64 回退每条目排空自动释放池，并记录进入打包阶段。系统只记录进程内存上限终止，尚不能从 Jetsam 栈确认本次峰值具体发生于哈希还是打包；需后续真机复签大型 IPA 验证。 |
| **2026-11-07** | **批量续签并发读取同一 Team 的 App ID 清单** | 手机日志中三个并发续签各自穿过 actor 冷缓存检查，同一秒重复发出三次相同的只读清单请求；写成功时仍须立即失效缓存，恢复性 `bypassCache` 也必须真实重拉。 | SideStore `SyncAppIDsOperation` 经 `TaskChainCoalescer.coalesce(key: "fetch_app_ids_\(team.identifier)")` 合并同 key 的在途请求，所有调用者共享结果；其普通 `DeveloperPortalProxy.fetchAppIDs` 不提供缓存绕过参数。 | **跟同 key 在途合并，不照抄全局 `Any/as!` 实现**：Seal 在门户 actor 内按 Team 合并，只读请求；成功结果遵守 5 分钟缓存，写入与 App Groups 修复递增代际并废弃旧请求结果。显式绕缓存调用不加入普通请求，且必发一次新请求；超时/会话恢复规则和所有 profile、签名、设备核验不变。 |
| **2026-10-30** | **导出证书的 `.p12` 兼容性与密码提示** | Seal 原先经 AltSign/OpenSSL 3 `PKCS12_create` 使用库默认加密参数；某些 iOS 签名工具无法解锁该文件，且手动设置密码容易输入不一致。 | SideInstaller `rust-core/src/p12.rs` 明确使用 PKCS#12 SHA-1 + 三重 DES，并用 10,000 次迭代生成受密码保护的 `.p12`；其发布说明注明此格式供 Keychain、OpenSSL 与 iOS 签名工具导入。 | **跟 SideInstaller 的兼容格式**：导出到文件固定使用密码 `1`，以 `pbeWithSHA1And3-KeyTripleDES-CBC` 加密密钥袋和证书袋，并写入 SHA-1 MAC（10,000 次迭代）；界面提示导入时输入 `1`，不再提供密码编辑或留空选项。LiveContainer 回调导出、签名和续签路径不变。证书包仅含证书与私钥，描述文件另由签名工具生成/管理。 |
| **2026-10-30** | **同 Team 回退续签后的应用账号绑定与证书状态** | 账号被删除后重新添加会产生新 UUID；profile-only 提交未写回新 UUID，应用证书状态仍按悬空 UUID 查钥匙串。早期记录还可能只在签名目标中保存 Team / 证书序列号，造成不同 Apple ID 签的 App 一起显示“待核验”。 | AltStore / SideStore 不把每个已安装 App 绑定到某个账号，续签用全局活动账号和证书；没有同形态的悬空 per-App UUID。 | **保留 Seal 的按应用账号绑定并补齐自愈**：续签和账号摘要从顶层或签名目标恢复 Team；证书状态按同 Team 账号及精确证书序列号检查钥匙串。profile-only 描述文件经设备端读回确认后，才把实际使用账号 UUID 写入应用记录。不会跨 Team 换绑，不要求旧证书私钥存在才允许描述文件续签。 |
| **2026-10-29** | **证书名额恢复时的候选展示与重读** | Seal 自身签名失败进入恢复时，旧筛选只展示当前 Seal 签名者；若 Apple 已不再返回它，仍可能有其他无本机私钥的开发证书可释放名额，但界面显示空列表。成功读取后的空结果还容易被误当成 Apple 请求失败。 | SideStore `CertificateProvisioningFlow.replaceCertificate` 读取 Apple 返回的全部 iOS Development 证书，并在用户明确选择后撤销；已撤销证书不会靠重复读取恢复。 | **跟完整候选清单与显式确认**：Seal 当前证书缺席时展示其他无私钥开发证书、标明本机影响并要求确认；仍在清单时排在其他候选之后。区分 Apple 请求失败、成功空清单和恢复会话未启动；不自动撤销。普通 App 签名继续保护 Seal 当前证书。 |
| **2026-10-28** | **兼容登录身份在后续门户请求中的连续性** | `-23782` 后的兼容身份只存于登录局部变量；签名、续签、证书同步/管理各自刷新 Anisette 并重建会话，导致后续请求仍带旧身份并返回 1100。 | SideStore `AuthManager.getAuthenticatedSession()` 每次取新的 Anisette 数据并据此构建 API 会话；登录流程保存账号 token/密码。它没有 Seal 的多 Apple ID 独立凭据，也没有 `-23782` 兼容身份回退标记。 | **跟会话新鲜度，补 Seal 多账号身份状态**：按账号把兼容身份标志保存在加密凭据中，所有 Apple 会话统一走工厂；正常账号仍原样使用 provider 数据。自动重新登录返回的新标志随 token 一起保存，不触碰其他账号或证书。对照：`upstream/SideStore/SideStore/Core/Auth/AuthManager.swift` 的 `getAuthenticatedSession()`、`upstream/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift` 的 `signIn()`。 |
| **2026-10-27** | **Wi-Fi 与 LocalDevVPN 分开报错、恢复直达** | 过去缺少 Wi-Fi 专项路径状态；LocalDevVPN 故障按钮沿用 Seal 设置页路由，用户还要再点一次才能打开 VPN。 | SideStore 将 LocalDevVPN 作为本地设备通道前置条件；当前核对到的代码没有独立 Wi-Fi 路径分流，也没有 Seal 失败抽屉到 LocalDevVPN 的相同跳转流程。 | **按 Seal 场景补充分流**：`NWPathMonitor(requiredInterfaceType: .wifi)` 先确认 Wi-Fi；无 Wi-Fi 报 `SEAL-INSTALL-700`，不把它说成 VPN 故障；Wi-Fi 可用时再探 LocalDevVPN 通道。LocalDevVPN 故障按钮直接打开 `localdevvpn://enable?scheme=seal`，无应用时转到 App Store。通道失败在边界返回，避免重复冷握手拖长错误反馈。 |
| **2026-10-27** | **首屏列表、通道阶段交接与续签通知回跳** | iPhone 14 Pro Max 真机日志来自 0.1.75（构建 24）：本地恢复记录可在 06:24:22 找回 LiveContainer 与 LiveContainer2；该版本没有首屏记录读取的开始/结束计时。07:11:42 批量通道检查为 0.0 秒，但 profile-only 每个目标仍有 2.4–2.9 秒本地前置检查；旧进度阶段只在门户阶段才切换。后台通知在 07:12:11 已发出、07:12:20 结果已从持久载荷恢复，但日志没有记录抽屉呈现。通知路由只由应用页观察，根 Tab 未在通知点击后切回应用页。 | SideStore `AppBootManager.performBootSequence()` 在启动时后台点火 Minimuxer，并在操作前确保就绪；操作流水线按实际工作阶段推进。它不替 Seal 提供本地应用记录的首屏发布策略或通知视图路由。 | **对齐但保留 Seal 的 RSD 活性核验**：本机持久列表先行发布，账号/钥匙串读取继续在后台；路由监听提前于异步点火；最终通道门禁通过后立即进入账号准备阶段；通知点击后先切回应用页，再由前台宿主稳定后呈现结果。并发启动检查仍单飞，死 RSD 会话仍须真实探测，不用“VPN 已连接”代替设备会话有效。安装推送/核验仍按各自真实完成状态报告。 |
| **2026-10-26** | **批量续签提速与新描述文件保证** | 本次核查发现，批量首检只调用 `isReady()`，每个应用之后仍重复 `start()` 的 RSD 健康检查；同一账号并行续签还会重复做实时 `listTeams` 会话核验。更重要的是，免费账号首份 profile 结果曾提前返回，未经过本轮创建时间校验。 | SideStore `FetchProvisioningProfilesOperation` 为目标调用 `DeveloperPortalProxy.downloadProvisioningProfile`，并未把 profile 写操作当成可复用的读取缓存。 | **保留真实写入并收紧验收**：合并的仅是同一时刻、同一账号的只读会话核验；批次先取得并强校验设备 UDID。每个目标仍独立请求 Apple 新 profile；免费/付费结果都过生成时间和有效期检查；有效期按秒校验“生成至过期”至少 7 天，并按当前时间拒绝已过期文件，不把网络耗时误算成有效期缩短；旧文件最多重新请求一次，仍不新便拒绝；完整重签与 profile-only 都比较 Seal 已记录的上一份，只有创建时间严格更晚才接受；注入后仍按 UUID 读回。profile 与 Anisette 均不做跨目标缓存。SideStore 对照：`upstream/SideStore/SideStore/Core/Operations/PipelineOperations/FetchProvisioningProfilesOperation.swift`。 |
| **2026-10-26** | **签名与批量续签结果抽屉退场** | Seal 在结果页点击完成时先清空会话，再让操作抽屉关闭；SwiftUI 因此先把内容切回签名配置页，造成结果抽屉与配置抽屉连续退场。批量结果也在外层动画完成前清空 | SideStore 的签名/续签采用 operation pipeline；检索其 SwiftUI 操作视图未发现与 Seal 同形态的「单张外层抽屉中切换签名结果内容，再由父层排队呈现其他抽屉」流程 | **不跟（无对应交接流程）⇒ 保留 Seal 的 SheetArbiter**：签名单项由外层 `onDismiss` 清理；批量结果等 `onDismiss` 后再清持久化载荷，防止动画中内容回切，并让待呈现操作仍通过既有仲裁串行交接。 |
| **2026-10-24** | **设备通道连接生命周期（签名要连两次、耗时）** | Seal 此前没有启动点火：通道靠签名流程内的并行预热 `channelStart` 临场建连，缓存过期/会话死亡就在签名前或安装前整轮重跑完整诊断；签前还有两道重复门禁（`requireReadyForSigning()` ＋ `requireReadyInstallChannel(beforeSigning: true)` 各探一次）；profile-only 被拒原因除 `SEAL-PROFILE-365` 外全部静默（log-49 实证偶发完整重签无从归因）。 | SideStore `AppBootManager.performBootSequence()`（`upstream/SideStore/SideStore/AppBootManager.swift`，逐行核实）：App 启动即后台并发 `startMinimuxer` 点火并以 `fetchUDID(forceLive:)` 验证一次，muxer 进程内常驻；每个操作前只调 `ensureMinimuxerReady()`（`MinimuxerWrapper.swift:195-209`，一次 `core.isReady` 状态查询）；失败恢复是**操作级** `withRemotePairingRetry`——重发现 RemotePairing 端口后把**同一个操作**再跑一遍，不拆会话、不全量诊断。 | **跟（MJ 2026-10-24 拍板用 SideStore 模型，自研三步方案作废）**：① 新增 `InstallChannel.prewarmAtLaunch()`（协议要求＋默认空实现），`MinimuxerInstallChannel` 实现：未配对跳过、就绪判据明确报 VPN 未连跳过、否则 `start()` 点火常驻，失败清熔断不毒化用户首次操作；`SealApp.init` 在保活启动后同点点火（快捷指令冷启动同路）。② 签前门禁去重：删第二道 `requireReadyInstallChannel(beforeSigning: true)`，只保留「等预热 `start()` ＋ `requireReadyForSigning()`」一道；安装前 `beforeSigning: false` 那道保留作签名期间断开的兜底。③ 操作级重试 Seal 本已具备同形态（注入瞬时失败重建 RSD/misagent 会话后原地重试一次、安装 3 次尝试不拆会话），本轮核实保留不动。④ **不跟细节**：缓存会话复用前的 RSD 级活性探测保留——2026-09-27 真机实证 `ready()` 标志位会把死 RSD 会话报成就绪，SideStore 的 isReady 判据在 Seal 当前绑定下识不破死会话，删探测违反「不出问题」底线；真状态订阅需改 RustBridge（当前绑定只有同步轮询），另案。⑤ 顺带补齐原因码日志：profile-only 准入改逐项判据、全部拒绝原因落 `SEAL-PROFILE-367`（365 保持专管「更新源未安装」）。 |
| **2026-10-22** | **门户 `listTeams` 重复调用与 2FA 中断后自动续跑** | 真机日志（构建 138）里一轮单 App 操作发 2–4 次 `listTeams`（每次 10–21 秒）：会话验证的 bypass 结果不回填私有缓存、主流程冷拉，证书/库存服务各自无缓存现拉。签名中途恢复登录撞 2FA（101a）时推送码随已中止的登录作废，账号页验证成功后原签名也不续跑。 | AltStore / SideStore 每次操作现拉团队列表、无跨服务缓存；2FA 中断后靠用户手动重来，无自动续跑机制。 | **不跟（上游没有）⇒ Seal 自研流程编排**：Team 列表缓存抽成跨服务共享的 `PortalTeamCache`（TTL 与新鲜度判据仍只有一份），验证的实时结果回填、证书/库存服务复用同一份；会话验证的 bypass 实时请求与撤销决策的最新证书清单**不省**。101a 按 A 方案处理：验证码入口仍只在账号验证页（沿 2026-10-20 条纪律），文案说清推送码已作废，失败页存下签名上下文，账号重新验证成功后自动续跑原签名（仅限当初签名的那个账号）。 |
| **2026-10-22** | **登录身份策略：默认 anisette 服务器与 client_info 归一化存废** | Seal 停留在 2026-10-16 跟随当时 isideload 得出的结论：默认 `ani.jkcoxson.com`（Windows 身份）、`authenticationClientInfo` 把公共服务器的 Mac/Xcode/Android 声明归一化改写为 Windows iTunes 串、GSA 请求 User-Agent 写死 `akd/1.0 CFNetwork/808.1.4`。真机实测（Seal-log_45）：多个既有账号 SRP 全程成功后在 apptokens 步被回 `-80046 / hsc=400`，同号 iLoader 正常；且 mac-ani 的 `<MacBookPro13,3>` 身份正中归一化名单，手动换服务器也会被改写回 Windows。 | iLoader 2.4.0：默认 anisette 换成 Jkcoxson (Mac)（`mac-ani.jkcoxson.com`，作者称更稳定）并移除 legacy Windows 服务器；isideload 已删除 `client_info_to_use` 归一化——`remote_v3::get_client_info` 原样采用服务器 `/v3/client_info` 的 client_info 与 user_agent（注释：身份可以写死，但 Apple 近来变得太快，直接取服务器值更合理），`base_headers` 把两者成对发给 GSA。 | **跟**（且 MJ 定为长期规矩：登录/anisette/身份路线以后跟随 iLoader/isideload）：默认服务器改 `mac-ani.jkcoxson.com`，`jkcoxson`、`sidestore-win` 两台 Windows 服务器退出目录（已保存选择由一次性迁移清掉）；删除身份归一化、原样直传；`ALTAnisetteData` 新增 `userAgent` 字段穿线，GSA 的 SRP/complete 与 `/auth` 两处请求头改用服务器 UA（空值回退旧值）。代价与 iLoader 换身份时相同：存量 ADI 身份戳不匹配，首次登录重新 provisioning、可能再过一次 2FA。此条取代 2026-10-16「SideInstaller 当前 Anisette client_info 归一化」一行的结论。 |
| **2026-10-21** | **Apple ID 被误标为凭据失效** | Seal 曾把整个 `SEAL-AUTH-102*` 前缀归为凭据拒绝；其中证书请求的模糊认证状态 `102c` 和设备环境握手失败 `102e` 会把本地账号错误改成“需要重新验证”。 | SideStore 的 SideSign 将 `incorrectCredentials` 与 `authenticationHandshakeFailed` 定义为不同错误；认证实现区分错误类型。[SideSign 错误类型](https://github.com/SideStore/SideSign/blob/main/Sources/Models/Errors.swift)、[SideSign 认证实现](https://github.com/SideStore/SideSign/blob/main/Sources/DeveloperPortal/Authentication.swift)。 | **跟明确错误语义，不按编号前缀推测**：只有显式凭据拒绝码会改账号验证状态；会话模糊错误与环境握手错误保持账号状态，允许重试。Apple 重新认证若要求 2FA，仍必须由用户在账号认证流程提供验证码。 |
| **2026-10-21** | **misagent 探测、描述文件注入与清单扫描的并发边界** | Seal 的 profile 清理、profile-only 健康探测/注入/写后读回、证书引用检查、安装后已安装核验和设备清单曾有不同闸门或漏传协调器；超时只停止等待，父租约过早释放后可与旧 FFI 重叠。 | SideStore 用户报告 #1443 记录到 Refresh All 中两个 `misagent_install` 近乎同时启动并出现 `BrokenPipe`；维护者回复称 idevice 内部会串行化，因此不能把该报告当成上游已确认的根因。参考：[SideStore #1443](https://github.com/SideStore/SideStore/issues/1443)。 | **按本仓实际 FFI 收口**：健康探测、注入、读回、清理、安装后核验和设备清单共享单飞闸门；非取消调用超时后保留设备租约，直到原生调用返回。清理重试只废弃 RemotePairing 的 Rust RSD 缓存，不重置整条安装会话；账号、导入和本地资料操作继续并行。SideStore 的实现细节不作为 Seal 安全保证。 |
| **2026-10-22** | **设备记录恢复与跨服务并发** | Seal 曾让 LaunchServices 图标恢复等待设备隧道；InstallationProxy 清单与 misagent 描述文件操作又共用一把查询闸门，导致互不相关的设备服务也互相挡住。前台操作等待 30 秒就失败，配对维护或描述文件维护还会推迟本机列表同步。 | SideStore 已安装 App 图标通过每个 `InstalledApp` 记录与应用支持目录的 `alternateIconURL` 持久化；`AppManager` 仅在卸载对账时暂停于任一 App 管理任务，签名/安装进度按 Bundle ID 独立追踪。SideStore 不提供卸载重装后的本机私有 LaunchServices 扫图标路径。源码：[InstalledApp.swift](https://github.com/SideStore/SideStore/blob/develop/AltStore/Core/Model/InstalledApp.swift)、[AppManager.swift](https://github.com/SideStore/SideStore/blob/develop/AltStore/Managing%20Apps/AppManager.swift)。 | **跟分资源状态、不照搬上游存储条件**：Seal 的 LaunchServices 图标扫描先于配对设备调用；InstallationProxy 和 misagent 分开调度，同服务内不可取消的原生调用保持单飞。前台事务排队可取消且不因固定 30 秒到期失败；本机列表只在签名、安装或续签可能改变应用存在状态时延后写回。设备安装仍按既有 RemotePairing 会话串行。 |
| **2026-10-21** | **卸载后的已安装列表与证书使用标签** | Seal 原先给每个已签 App 写入同一个 `com.mjorb.seal.installed-app` UTI，且没有读取这个标记；LaunchServices 全量扫描按“第一个包含 Seal 的 selector”提前返回，可能漏掉另一 selector 独有的 App。设备端 profile、完整安装清单与逐项核验又没有共用查询闸门，原生 FFI 超时后继续查询会重叠。 | SideStore `InstalledApp.installedAppUTI` 以重签后的 Bundle ID 生成独立 UTI（`io.sidestore.Installed.<bundleID>`）；`AppManager.reconcileInstalledApps()` 用 `UTType(...).isDeclared` 清理已卸载的托管记录，同时跳过正在管理的 App。其全量续签选择仍来自本地活动记录。SideInstaller 是首次部署 SideStore / LiveContainer 的设备端引导工具，不负责 SideStore AppManager 的卸载对账。源码：[SideInstaller](https://github.com/FrizzleM/SideInstaller)。源码：[InstalledApp.swift](https://github.com/SideStore/SideStore/blob/develop/AltStore/Core/Model/InstalledApp.swift)、[AppManager.swift](https://github.com/SideStore/SideStore/blob/develop/AltStore/Managing%20Apps/AppManager.swift)。 | **跟逐 App UTI 标记与持久化应用状态**：Seal 新签安装包添加 Bundle ID 独有 UTI，安装后从待安装 IPA 的主 `Info.plist` 确认标记存在才持久化标记版本。LaunchServices 两个 selector 合并并按 Bundle ID 去重；若只有一个 selector 可读且没有 Seal 阳性对照，则不当成完整快照，再转 installation proxy 完整用户 App 清单。设备端 profile / 完整清单 / 逐项核验共享原生调用单飞闸门，超时不取消底层 FFI，也不再紧接着叠加查询。设备来源不可用时保留旧记录为未知；Seal 按现有产品语义把确认卸载的记录移出“已安装”列表、保留本地 IPA 和签名材料。 |
| **2026-10-20** | **批量续签的应用归属** | 续签规划此前只检查 `belongsInInstalledList`，设备扫回、只有 Apple profile 信息的第三方应用也会进入队列并显示“需要导入 IPA”；这些记录没有实际签名证书序列号与设备标识，无法证明由 Seal 签出。 | AltStore FAQ 将 “My Apps” 定义为由 AltStore 侧载的 App 列表，没有把任意设备安装项当作自身管理记录；[AltStore FAQ](https://github.com/altstoreio/FAQ/blob/main/altstore-world/your-altstore.md)。 | **跟管理归属边界**：批量续签只纳入 Seal 自身或具备持久化签名身份（映射 Bundle ID、Team、证书序列号〔可记录在签名 target〕、签名设备标识和 profile 到期时间）的已安装记录。设备扫描记录继续留在“已安装”，不进续签队列；完整签名证据缺 accountID 时仍进入队列并提示恢复账号。 |
| **2026-10-20** | **Apple ID 会话失效后的凭据恢复** | Apple ID 密码已加密保存在 Keychain，`AppleAccountClient.reauthenticate` 已实现但没有调用点；签名 / 续签遇到旧 authToken 只退避，随后要求用户手动重新验证；5 分钟 Team 缓存可能跳过真实会话检查。 | AltStore / SideStore 不自动用保存的 Apple ID 密码处理 1100，会话恢复由用户重新登录。 | **因 Seal 的用户要求不跟手动登录**：在绕过 Team 缓存的只读查询反复确认会话失效后，才尝试已有密码；确认 Apple ID 与原 Team 一致后保存新会话并保留 P12。签名 / 续签不自动提交 2FA；Apple 要求验证码时，失败恢复按钮直达现有账号认证表单，由用户输入 Apple 验证码。相同 Apple ID + Team 会合并原账号记录并保留 P12。不会因一次 App ID / 证书写请求失败而重放整条签名事务。 |
| **2026-10-29** | **Seal 应用内自更新与本机钥匙串身份** | 旧包可能没有显式钥匙串访问组，而新版候选把描述文件的 `Team.*` 模板签成实际组；未指定访问组的查询会命中不同旧副本。1.0.0 自己签出首个 1.0.1 更新，单改新版签名器无法保护这次升级。 | Apple 文档说明应用 ID 是默认钥匙串组，显式访问组改变条目归属：[Keychain sharing](https://developer.apple.com/documentation/security/sharing-access-to-keychain-items-among-a-collection-of-apps)、[`kSecAttrAccessGroup`](https://developer.apple.com/documentation/security/ksecattraccessgroup)。 | **按固定组恢复数据**：新版启动按主程序实际签名应用标识优先读取 Apple ID 凭据、P12、备份钥匙和 Anisette；旧组仍可访问时复制到固定组，不删除旧项，UUID 旧键不覆盖固定组已有值。自签时新 profile 允许旧组就保留，否则回到应用 ID 默认组；撤销访问组差异硬拦截。Team / Bundle 自更新核对仍在。旧组无权访问、卸载导致数据消失等情况无法凭新版代码凭空恢复，需真机升级验证。 |
| **2026-10-20** | **Seal 卸载重装后的首次接管判定** | 首次本机接管按运行签名证书序列号检查本机 P12，但私钥只通过 `Accounts.json` 中的随机账号 UUID 定位；卸载会清掉账号文件和 `Seal.sqlite`，重加账号生成新 UUID，旧 Keychain 条目因此成了未索引材料。 | SideStore 的续签身份来自当前已安装产物，profile-only 刷新不要求本地 P12；它没有 Seal 这条一次性自管理接管门槛。 | **保留 Seal 一次性接管，但不把随机账号 UUID 当作接管证据索引**：在同一 Keychain service 中枚举可读账号 secret，再以运行签名证书序列号验证 P12；只有确实没有匹配私钥时才触发首次完整重签。续签执行与证书页共用判据。 |
| **2026-10-20** | **跨团队 IPA 的 App Group 注册** | 0.1.35 将 IPA 中的 App Group 原值直接交 Apple；日志显示 LiveContainer 可复用已有 App ID（需新建 0），但创建 `group.com.SideStore.SideStore` 被 Apple 拒绝，当前团队列表已有对应的团队后缀组。 | SideStore `FetchProvisioningProfilesOperation.adjustedGroupIdentifier` 将外部 App Group 转为当前 Team 可管理的标识，优先复用团队组，再创建映射组，并用该组配置 App ID/profile。 | **跟 SideStore 的 Team 归属做法**：签名前读取当前团队 App Group 清单；IPA 原值已属于本团队则保留，否则使用 `.<TeamID>` 映射，并在 Portal entitlement、App ID 分配和 profile 校验三处复用同一结果。此结论覆盖 2026-10-19 行中的 App Group「按 IPA 原值提交」部分；Bundle ID 与版本规则不变。 |
| **2026-10-19** | **Seal 实时身份含无 profile 的扩展目标** | `InstalledIdentity.canSafelyIdentifySigners` 允许 CMS 签名者可读、但本地扩展 profile 缺失的目标；实时续签判据却又要求每个目标都提供 Team ID，前后不一致。 | SideStore 的续签身份以已安装产物签名证书为准，不依赖旧 profile UUID；描述文件属于续签时从 Apple 重新取得并注入的材料。 | **跟已安装签名者为身份依据**：当扩展 Team ID 缺失时，仅在其 CMS 序列号与主程序一致的前提下继承主程序 Team；任何已读出的不同 Team 或签名者仍拒绝 profile-only。Seal 保留自己的多目标身份校验。 |
| **2026-10-19** | **移除 IPA 总解压体积和标识符的 Seal 自定义格式；更新版本遵循 Apple 格式** | Seal 曾对 IPA 解压总量设 8 GB 默认拒绝线，并在 Bundle ID / App Group ID 上生成 `.seal.<TeamID>` 或扩展哈希格式 | Apple 的 4 GB 解压后体积表是 **App Store Connect 上传限制**；`CFBundleShortVersionString` 要求三段以点分隔的整数；App Group 使用已注册的 `group.<name>` 标识符，Apple/团队负责授权 | **按官方职责划分**：移除本地 IPA 总体积硬上限，不把 App Store 上传限制当成本地侧载限制；保留溢出、路径、条目数、元数据读取和磁盘空间检查。Bundle ID 不再生成 Seal 前缀/哈希；扩展保留原 ID 与主 ID 的既有后缀关系，无法推导关系的 ID 原样保留。App Group ID 按 IPA 原值传给 Apple；不对既有标识符做后缀猜测式改写，避免破坏真实应用组。更新按 Apple 的三段 ASCII 数字版本解析，读取最新正式发布并按数字版本比较；允许跨主、次版本升级，不设补丁号上限，较早的历史 Release 不会覆盖 feed 中最新发布。此结论覆盖下方 2026-10-10 / 2026-09-29 对 App Group 映射的历史记录及 2026-10-19 10:59 对版本系列限制的旧结论。依据：[Apple build size limits](https://developer.apple.com/help/app-store-connect/reference/app-uploads/maximum-build-file-sizes/)、[CFBundleShortVersionString](https://developer.apple.com/documentation/BundleResources/Information-Property-List/CFBundleShortVersionString)、[App Groups entitlement](https://developer.apple.com/documentation/BundleResources/Entitlements/com.apple.security.application-groups)。 |
| **2026-10-18** | **新签名 Bundle ID 默认值与已安装身份复用** | Seal 原先由 mapper 隐式改写输入值，并追加 `.seal.<TeamID>`；签名面板显示值不一定等于最终签名值，恢复扫描还依赖 Seal 自己的格式 | SideStore 的 `appendTeamID` 选项会在新签名默认 ID 后追加 `.<TeamID>`；同 Team 已安装 App 复用持久化的 `resignedBundleIdentifier`，扩展继承主 ID 并保留原后缀。AltStore 同样优先复用同 Team 的已保存 ID | **跟身份可见与续签复用原则**：新导入的签名面板显示 `原 Bundle ID.<TeamID>`，用户可编辑；mapper 只使用输入框实际值，不再暗中改写或追加 `.seal`。本地只拦空值和 Apple 文档明确不支持的字符，反向域名样式交给用户，注册是否成功由 Apple 裁定。覆盖更新/续签沿用已记录身份，扩展沿用主 ID。恢复只剥离与可信 Team 完全匹配的 Team 后缀或历史 `.seal.<TeamID>`，其余格式保留；扩展关系交由设备安装查询，不按前缀推断。 |
| **2026-10-16** | **SideInstaller 当前 Anisette `client_info` 归一化** | Seal 会把旧 Mac/Xcode 或 Android 声明身份当作不可用服务器跳过，缩小可用服务集合 | SideInstaller/isideload 的 `client_info_to_use` 将这类旧身份统一替换为 Windows iTunes 身份，并让 provisioning、登录和后续认证共用该有效身份 | **跟**：Seal 按同一规则归一化身份和 User-Agent，再将归一化结果写进 ADI 身份戳；不替换 Rust 登录模块，不清 identifier 或既有账号会话。2026-10-16 对 `ani.jkcoxson.com`、`ani.sidestore.io`、`ani2.stikstore.app` 的 `/v3/client_info` 连通性均为 HTTP 200。 |
| **2026-10-16** | **扩展描述文件与 App ID 名额** | 原策略将所有含扩展 IPA 默认独立，浪费 App ID 名额 | SideStore 按 target 分别准备身份，优先保证运行时扩展完整性 | **按扩展分配**：普通应用（含 Seal）的扩展默认共享主描述文件；确实不兼容时单独申请并报告原因。LiveContainer 不再按名称强制独立；完整重签时也重新按实际权限判断共享条件。签名日志列出每个不兼容扩展与本次所需 App ID 数，门户写入前按 Apple 返回的可用名额预检。 |
| **2026-10-19** | **扩展权限读取与共享决策** | Seal 的共享判断曾只比权限键，AltSign 与 SideSign 的实际签名读取又可能把解析失败降成空权限 | SideStore 为目标分别准备 profile；上游没有可直接套用的“任意多个扩展一定共用主 profile”保证。SideSign 的签名准备需要真实目标权限参与 profile 匹配 | **按目标能力混合分配**：比较权限键和值以及映射后的 App Groups；仅不能由主 profile 授权的目标独立申请。Portal 预检与 SideSign 实际 Mach-O entitlement 读取都在解析失败时抛错，不以空权限继续签名。目标拓扑与权限真机验收仍待 CI/设备验证。 |
| **2026-10-17** | **SideStore 证书名额满后的撤销交互** | Seal 原来在签名失败后由一个确认动作自动撤销账号下所有本机无私钥的证书；用户看不到逐张影响，也可能一次撤多张 | `CertificateProvisioningFlow.replaceCertificate` 只筛 iOS Development 证书，调用 `resolveRevocation` 让用户选择要撤的证书；用户选择后才逐张撤销并继续申请新证书 | **跟交互与单张撤销**：失败抽屉打开逐张选择器，显示到期时间、Team ID 和本机可确认影响；二次确认后重拉 Apple 清单，只撤用户所选且仍满足条件的一张，再重试签名。所有运行中 Seal 的真实签名目标都从候选中排除；受影响应用按已有 `CertificateRevocationImpact` 判据恢复。 |
| **2026-10-15** | **SideInstaller / isideload 客户端身份来源** | Seal 曾把服务器 `/v3/client_info` 返回的身份原样当 `X-Mme-Client-Info`（默认服务器返回 Xcode 身份 ⇒ SRP 前 HTML 503）；随后改成「按桌面/非 Xcode 过滤」，又因设备上的 ADI 仍是旧身份建的而收到 `-80045` | REA 主二进制 + 逐台实测其内置目录 15 台服务器：二进制里只有一条非 Android 身份字面量 `<Mac15,7> <macOS;27.0;26A5378j> <com.apple.AuthKit/1 (com.apple.akd/1.0)>`，其中 8 台服务器返回被边缘拒掉的 Xcode 身份而它仍能登录 ⇒ 身份不取服务器返回值 | **跟身份单一事实来源**：固定声明该 macOS/akd 身份，服务器只提供 `user_agent`；ADI 状态带身份戳，不匹配即作废并重新 provisioning。身份与服务器解耦后，多台兜底列表可安全保留，stikstore 这类 Xcode 身份服务器也不再是必失败。 |
| **2026-10-15** | **AltSign 原生子模块锁定** | Seal 已把 AltSign 切为本地 SwiftPM path，但嵌入源码树不含 `ldid`、`minizip-ng` 两个 Git 子模块；ldid 还锁定了 `libplist` 子模块，未初始化时 CI 找不到 `plist/plist.h` | AltSign 的 `NativeBridge` 直接包含其 `.gitmodules` 中锁定的 ldid/minizip-ng 代码，ldid 再以 Gitlink 锁定 libplist | **跟完整锁定树**：所有 iOS 构建工作流先拉取 AltSign 记录的两个精确提交，再初始化 ldid 的递归子模块后解析本地 SwiftPM 包；不拉取浮动最新版。 |
| **2026-10-14** | **SideInstaller / isideload App ID 名额预检** | Seal 只读取 `appIds`，丢弃 Apple 同一回复的 `availableQuantity`。因此日志可见“当前存活 8 个”，却不知道 Apple 当前只允许新建 0 个；多扩展应用会按目标逐个创建，额度不足时可能留下部分新建的 App ID | SideInstaller 的 `list_app_ids` 解析 `maxQuantity` / `availableQuantity`；只有 Apple 返回非负可用数且不足时，才在任何 `add_app_id` 前停止；字段缺失或负数时仍让 Apple 最终裁决 | **跟**：AltSign 返回 App ID 清单及 Apple 配额，Seal 在创建前比较本次真实新增数量和 `availableQuantity`，不足时零写入结束；保留原有 Apple 错误兜底。 |
| **2026-10-14** | **AltSign 构建来源一致性** | `upstream/AltSign/**` 触发 CI，但 Seal 的 SwiftPM 包仍锁定远程 revision，仓库内认证修复不会参与编译 | SwiftPM 本地 path 依赖会把受版本控制的当前源码直接交给 Xcode 构建 | **跟本地源码构建原则**：AltSign 改为 `path: upstream/AltSign`，CI 的触发路径和实际编译输入一致。 |
| **2026-10-15** | **SideInstaller / isideload 双重认证端点契约** | Seal 曾混入 Xcode/BuddyML 与 plist 手机验证码格式，导致部分账号在输入回调前报 `-22411` | isideload 使用同一 Android `akd` 请求身份；可信设备为 XML plist，手机验证码为 JSON，路径为 `PUT /auth/verify/phone` 与 `POST /auth/verify/phone/securitycode` | **跟**：所有认证请求使用同一 `akd` 身份；可信设备保持 XML plist，手机验证码为 JSON `PUT`/`POST`，并保留 `hsc=409` 时直接显示输入。 |
| **2026-10-15** | **SideInstaller / isideload Android ADI 认证身份** | Seal 曾把不同项目的 Pixel 8 / Apple Music 与 Xcode 身份混进本地 Android ADI 流程，真机构建 15 在密码验证前连续收到 HTML 503 | SideInstaller/isideload 的可工作组合是 Pixel 7 / Android 14 `com.apple.akd/1.0` 与 `akd/1.0 CFNetwork/808.1.4`；所有认证请求关闭空闲连接复用 | **跟**：本地 ADI、GrandSlam 和验证码端点统一到此组合；每次认证请求走新连接；不主动清除 `adi.pb` 或设备标识，只有 Apple 明确 `Device not provisioned` 时重新 provision。 |
| **2026-10-14** | **SideInstaller / isideload GrandSlam 连接生命周期** | `ALTAppleAPI` 用一个长期 ephemeral `URLSession` 发送所有 GrandSlam `init` / `complete` 请求，仍会复用该 session 的空闲连接 | SideInstaller 依赖的 isideload 在 `GrandSlam::build_reqwest_client` 中设置 `pool_max_idle_per_host(0)`，注释明确为每个请求使用新连接，以规避 GSA 在复用连接上返回认证失败 | **跟连接隔离原则**：仅认证请求改用每请求一个短生命周期 `URLSession`，完成即 `finishTasksAndInvalidate()`；不改 `client_info`、不更换本地 Anisette 策略。 |
| **2026-10-14** | **SideInstaller / isideload 429 重试** | Seal 已把 Apple 的临时拒绝归类为可恢复错误并提示用户等待后手动重试 | SideInstaller 对部分 GrandSlam 请求自动等待 2 秒、5 秒后重发 | **不跟**：账号刚被拒绝后自动连续重登会放大 Apple 限流；保留一次操作一次请求的行为。该差异不参与 `-80045` 的身份校验。 |
| **2026-10-14** | **SideInstaller / isideload URL Bag** | Seal 仅使用已验证的 GrandSlam 和认证固定端点，失败发生在初始 GrandSlam 登录之前 | SideInstaller 先以 Mac 身份读取 URL Bag，再取得部分认证 URL | **不跟**：当前请求端点明确且初始登录早于 URL Bag 所覆盖的步骤；引入动态端点会扩大认证面，不能解决本次 `-80045`。 |
| **2026-10-14** | **GrandSlam `-80045` 的 Anisette resync 字段** | Seal 已能对 `-80045` 取出状态字典，但最初误把 `X-Apple-I-MD-DATA` 当作 `Status` 的字段，因而拿不到 Apple 要求同步的 SIM，自动重试未触发 | GrandSlam 协议参考将 `X-Apple-I-MD-DATA` 列为认证 `Response` 的同级 resync 字段；SideStore 当前故障报告也表明这轮 Apple 登录变化并非单一 Apple ID 状态 | **跟协议字段层级**：从 `Response` 取 SIM、保留 `Status` 回退；SIM 本身是同步指令，不能只依赖部分响应存在的 `hsc=434`。不改 client info 身份、不清 adi.pb 或标识。 |
| **2026-10-12** | **LiveProcess 运行时注册（LC2 多任务）** | 已验证 IPA 含 `LiveProcess` 并不足以代表系统已注册该扩展：普通扩展包默认共享主 profile，旧记录还可 profile-only 延续此拓扑 | SideStore 的签名目标按 bundle 分别准备并保留；没有“扩展能力被主包覆盖即可共用描述文件”的运行时注册假设 | **2026-10-19 更新并覆盖旧迁移规则**：按本轮可读取的 target entitlements 重算；能共享的沿用主 profile，只有真实不兼容的扩展独立。旧策略标签和 profile UUID 不锁住分配；只有已安装扩展二进制缺失或目标集合无法确认时才完整重签恢复。 |
| **2026-10-12** | **扩展 / App Group 完整性（LiveProcess）** | 共享 profile 判据只看门户可提交 feature，未映射的 `increased-memory-limit` 被忽略，LiveProcess 错用主 profile；遗留失败分支可删除 `.appex` 后继续安装，profile-only 无法修复已删二进制 | SideStore 保留所有签名目标，不以删扩展换取表面成功；公开 feature API 同样不能表达全部原始 entitlement | **保留目标完整性，更新续签拓扑判据**：签名不删除扩展；共享兼容性由实际 entitlement 键和值决定，门户最终 profile 与设备读回作为结果依据。原始 IPA 可重建旧 entitlement 快照；已安装二进制确实缺扩展时，profile-only 无法恢复二进制，转完整重签。 |
| **2026-10-12** | **导入 Seal IPA 的覆盖安装结算** | 导入 Seal 更新会新建一条带 `replacesInstalledAppID` 的记录；新进程已确认候选身份时，`SelfAppRegistrar` 却只把运行身份写回旧记录，且用普通 `save` 留下新记录的替换标记。该标记是待签名页的可见性边界，因此用户每次点签名都会回到待签名 | AltStore / SideStore 的自更新由各自的 update/install operation 收束，未找到可直接复用的、同时维护 Seal 本地双记录与自替换事务的实现 | **不跟（上游没有同一持久化模型）⇒ Seal 自有事务修复**：只在新进程已确认候选安装的 `.settle` 分支，选择指向旧 Seal 的导入替换记录，以 `commitInstalledReplacement` 原子删除旧记录、清空替换标记并保存真实运行身份；安装未确认路径完全不动。 |
| **2026-10-10** | **签名／续签原始异常的失败语义** | 单次签名与批量续签分别把未包装异常压成 `SEAL-SIGN-500`／`SEAL-RENEW-500`；Apple 超时被用户看成“未知错误”，日志也无法稳定关联到同一次失败 | AltStore / SideStore 的操作层直接抛底层错误给各自 UI；未发现可复用的、跨签名入口的语义失败合同 | **不跟（上游没有）⇒ Seal 自有边界**：新增 `FailureClassifier`，只对已确认的 Apple 限流／网络错误赋予动作；已有 `ImportFailure` 原样透传，未知错误保持“未确认 + 复制诊断”。单签与批量续签都通过同一分类器；诊断使用关联 ID、邮箱和请求 URL 脱敏。 |
| **2026-10-10** | **App Group 数组确定性排序**（LiveContainer 主包/LC2 共享目录不一致） | Seal 把原包 group ID 映射成 `*.seal.<TeamID>` 后，两包 `com.apple.security.application-groups` 集合相同但顺序相反（主包 [SideStore, AltStore]、LC2 [AltStore, SideStore]）；LiveContainer 取第 0 个当共享目录 ⇒ 各写各读。第一轮修法（`assignAppGroups` 内排序 + Info.plist 落盘排序）真机无效：重签时 App ID「能力已满足」跳过更新，且 Apple 的 `assignApplicationGroupToAppId.action` 不重排已有绑定；实测还证实 LiveContainer 读的是**二进制 entitlements** 而非 Info.plist | AltStore/SideStore 没有 Seal 式 group ID 映射（它们的 App Group 即原包 ID），`CodeSignerAPI.prepare` 原样用 profile 顺序，无排序概念 | **不跟（上游没有）⇒ Seal 自有**：上游签名器 `AppBundleSigner.prepare` 在序列化写二进制前对 app-groups 按字母排序（`upstream/SideSign/.../CodeSignerAPI.swift` 内注记），不依赖 Apple 侧顺序；安全依据是 iOS 与 Seal 自检（`permits`）均按集合校验、顺序无语义。`assignAppGroups`/Info.plist 两处排序保留以保三处一致。 |
| **2026-10-03** | **签名/续签再提速三件套**（用户需求「速度特别快」） | ① 批量续签逐 App 重拉 `fetchTeams`/`ensureDevice`/`fetchAppIDs`（3 App=9 次冗余 RTT）；② `CodeSignKit` 全仓 `import Crypto`（swift-crypto 纯 Swift SHA-256，无硬件加速）；③ 快捷指令后台轮每轮**全量**续签所有已安装应用 | ① SideStore `FetchProvisioningProfilesOperation` 用 `TaskChainCoalescer` 合并请求、复用 `sharedContext.appIDs`（思想同源，但它是单 App 内合并，Seal 是跨 App 批量去重）；② 上游同样 `import Crypto`，没有 CryptoKit 分支；③ 上游后台刷新同样全量（`BackgroundRefreshAppsOperation` 直接 `refresh(...)`，无过期窗口过滤） | **三处都是「不跟（上游没有）⇒ 本仓自研」** ✓：① portal actor 内 5 分钟 TTL 读缓存（`addAppID` 成功即失效、`bundleIdentifierUnavailable` 恢复性重拉 bypass）；② 新增 `FastSHA256`（`#if canImport(CryptoKit)` 走 ARM SHA 硬件加速，Linux 保持 swift-crypto，输出逐字节一致，public API 零改动）；③ `PredictiveRenewalPolicy`（后台轮只续 48h 内到期的，窗口按上次间隔自适应放宽，手动「续签全部」照旧全量）。**安全边界**：只缓存读（`fetchProvisioningProfile` 是写操作，逐目标真发）；未知过期时间 fail open；后台 total==0 静默不弹 `SEAL-RENEW-001`。守卫 **R112**（8 断言 + 9 变异）。 |
| **2026-10-02** | **导入 Seal 自身 IPA、版本号相同时能否覆盖更新**（用户需求） | `hasPendingUpdateSource` 只比较营销版本 ⇒ 同版本导入的新包被判「无更新」⇒ 走 profile-only（只换描述文件、从不安装）⇒ 新包永远装不上 ✗ | **上游没有这个概念** ✗：SideStore 的自更新走**版本号驱动**的更新通道（`UpdateAppOperation` / 内置更新检查比 `CFBundleShortVersionString` 与更新源），不存在「导入同版本 IPA 文件覆盖安装」这条路径；它的自替换只出现在 install / update / resign 管线里（见 2026-09-25 那行） | **不跟（上游没有）⇒ Seal 自有机制** ✓：`hasPendingUpdateSource` 在版本一致时再看**源包内容指纹**（导入时流式算源 IPA 的 SHA256，存 `AppRecord.pendingUpdateSourceFingerprint`；自替换结算成功后由 `SelfAppRegistrar.atomicallyApplyInstalledIdentity` 清掉，自愈）。**安全边界**：指纹为空（老记录 / 已结算）时回落为纯版本比较 —— 续签时没导入新包不会触发重装，1.3.17「续签全都要重装」的坑不会回来；不能用 `hasPendingSelfUpdateSource` 那个标志代替（自替换走不到清它的普通安装路径，对 Seal 恒为真）。 |
| **2026-10-01** | **已存在 App ID 的能力更新**（Seal 自替换完整重签失败） | Seal 能从 `fetchAppIDs` 读到 `ALTAppID.features`，并在诊断中识别“完全一致”，但仍无条件调用 `updateAppId.action`。真机日志显示 Seal 的目标 App ID 已可复用且能力一致，重复写入被 Apple 以临时错误拒绝，外层误显示为“App ID 创建失败” | SideStore `FetchProvisioningProfilesOperation.updateFeatures` 逐项比较 `targetFeatures` 与 `appID.features`；全部满足时直接返回既有 App ID，不发 `updateAppId`。它不关闭门户上已有的额外能力，只补本次需要而缺失/关闭的开关 ✓ | **跟** ✓：Seal 新增同义纯判据，已满足时跳过重复能力写入；首次签名、能力变更及 App Group 关联保持原路径，不把短路扩大到 profile-only 以外的缺失身份场景。 |
| **2026-10-01** | **签名与续签帮助内容** | 旧帮助仍写成仅电脑配对，未交代 iOS 27 手机端配对、LocalDevVPN 验证、profile-only 回退与快捷指令续签，和实际链路脱节 ✗ | SideStore 将首签与 refresh 分成独立操作：首次准备身份和 profile，续签仅更新 profile；配对与通道就绪是前置条件 ✓ | **跟其流程分层，不新增行为** ✓：Seal 保留原有折叠卡 UI，将快捷指令自动续签收进“使用指南”末尾；不承诺后台必然成功，身份或设备端核验不成立时明确回退完整重签。 |
| **2026-09-30** | **iOS 27 手机端首次配对（无需电脑）** | Seal 仅有电脑配对助手写入或手动导入配对文件；已装到手机后不能自行开启 Remote Pairing Host ✗ | **SideInstaller `PairingController.swift` + `rust-core/src/pairing.rs`**：Rust `PairableHost` 监听端口、生成 pairing file；Swift `NetService` 发布 `_remotepairing-pairable-host._tcp` 及 TXT 记录，系统在「设置 > 隐私与安全性 > 开发者模式」确认配对和 PIN；成功后才把文件交给后续连接链路 ✓ | **跟其协议 Host 和 Bonjour 广播，不照抄其凭据落盘方式** ✓：Seal 把 Host 文件作为候选导入现有 `PairingStore`，继续用既有的「验证失败恢复上一份配对」事务和 `MinimuxerInstallChannel.diagnose()`，不引入第二套安装通道；iOS 27+ 隐藏电脑助手、导入和导出入口，iOS 26 及以下保持原路径。`LocalDevVPN` 是配对完成后的通道验证，不参与生成系统配对码。SideInstaller 代码受其非商业源码许可约束，仓库与 App 的开源许可页均保留归属；协议库 `jkcoxson/idevice` 为 MIT。 |
| **2026-09-30** | 🔴 **profile-only 首项 `NoConnection` 与快捷指令冷通道** | `start()` 只核验 RSD/UDID；其 900 秒缓存未能证明 `misagent` 描述文件服务可写，真机首个 `installProvisioningProfile` 仍会 `NoConnection`，外层再固定等 8 秒重试 ✗ | SideStore `BackgroundRefreshAppsOperation` 只在后台刷新前固定等待 1 秒；`MinimuxerWrapper.ensureMinimuxerReady` 只检查核心 ready，`installProvisioningProfiles` 直接调用 `minimuxer.core.installProvisioningProfile`。它有 RemotePairing 端口持久化/失败重查，但没有 RSD + misagent 的短时健康租约 ✓ | **不照抄固定等待，保留上游端口自愈并补 Seal 的服务级判据** ✓：`dumpProfiles` 和 `installProvisioningProfile` 在 RustBridge 中同经 `connect_to_rsd_services::<MisagentClient>()`，因此仅以无副作用 `copy_all` 预热实际服务；20 秒租约内复用，预热与 Portal 请求并行，且与注入同受单飞保护。普通探测失败时只 `RustIdevice.invalidateConnection()` 废弃 RSD 缓存，保留配对/provider 并即时重建一次；探测**超时**时不并发重试，而交由既有污染闸门在下一轮 `reset + start` 后继续。真正注入若仍遇瞬时通道错误，仅对同 UUID 的幂等写入立即窄恢复后重试一次。设备 profile 枚举**绝不**参与 profile-only 准入，写后逐份读回核验仍为最终正确性判据。 |
| **2026-09-29** | 🔴 **profile-only 续签为什么慢**（用户「续签必须快」，一字一码读 SideStore 续签几秒成功的原因） | `prepareProfileOnlyRenewal` 无条件 `prepare(.layoutOnly)` 解压 IPA（大包 30–35 秒，可续签从不产出新 IPA）；并复用完整签名的 `provisioningProfiles` 对每个目标 `registerAppID`+`updateFeatures`+`assignAppGroups` —— 这些首签已建好，续签纯冗余、徒增限流 ✗ | SideStore `PipelineStepDefinition.refresh` 只 5 步（`updateAppCertificate`/`verifyCertificate`/`fetchProvisioningProfiles`/`cacheResignedMetadata`/`refreshApp`）、**不解包**；`FetchProvisioningProfilesOperation` 用 `TaskChainCoalescer` 合并 `fetch_app_ids`/`fetch_app_groups` 请求、复用缓存 `sharedContext.appIDs`；`updateFeatures` 有「`appID.features` 已满足则跳过」短路（`:276-286`）；`updateAppGroups` 无 group 直接跳过 ✓ | **跟其「换 profile、不重发能力写请求」的骨架，且更彻底** ✓：① `SigningTargetRecord` 由「存权限键」升级为持久化 `entitlements` 键值对（自定义 Codable 向后兼容）；② 续签从记录重建权限集、**免解压**（`reconstructProfileOnlyRenewalTargets`，记录缺失才回落慢路径）；③ 新增 `renewalProvisioningProfiles` **根本不碰** register/updateFeatures/updateAppGroups（SideStore 短路后仍会发 updateFeatures/updateAppGroups），只「读 App ID 列表 + 下载 profile」。**两处刻意不照抄**：① 不照 SideStore `appID.features` 回填短路 —— Seal 的 `ALTAppID.features` 只写不读、回填无证明，照抄有静默丢能力风险；改以 `validateEntitlements` 逐键对账兜底（`valuesManagedBySigner` 白名单外的键缺了/值变了报 401/402 引导完整重签），把「盲跳过」升级成「有条件跳过」。② 远端缺已装目标 App ID 时转入标准 App ID 准备流程，由 Apple 对实际额度裁决；不因“续签”入口额外预拦。旧拒绝规则已由 2026-10-19 覆盖 |
| **2026-09-29** | 🔴 **后台保活是否要靠「后台定位」第二路**（锁屏续签被音频中断挂起的根因，用户「按最牛的方式来」） | `BackgroundKeepAliveService`（静音音频）单一保活，音频被来电/闹钟/路由变更/媒体重置打断后自愈有空窗，进程被挂起则续签半途而废；对照 6 个依赖 LocalDevVPN 的同类 IPA（AirCard / Eagle / Husk / LocalDevVPN / StikDebug / 定位）拆包，稳定者普遍 `audio + location` ✗ | SideStore `BackgroundServices/BackgroundLocationService.swift`：`allowsBackgroundLocationUpdates = true` + `pausesLocationUpdatesAutomatically = false` + `showsBackgroundLocationIndicator = false`（三个关键开关齐备）；`AltStore/Info.plist` 声明 `UIBackgroundModes` 含 `location`；授权处置 notDetermined→`requestAlwaysAuthorization`、authorizedAlways/WhenInUse→`startLocationUpdates` ✓ | **跟其技术、不跟其互斥** ✓：Seal 复用上游定位保活的三个关键开关与授权分级，新增 `LocationKeepAliveService`。**两处有意不同**：① 上游 `BackgroundAudioService` 与 `BackgroundLocationService` **互斥二选一**（各自 `start()` 里先 `stop()` 对方，由 `backgroundServiceMode` 用户选择）；Seal **同时跑** audio + location 双保险 —— 锁屏续签不允许「音频被中断就挂起」，而上游是用户手动挑一种。② 上游用 `kCLLocationAccuracyThreeKilometers` + `distanceFilter = 4`（省电档）；Seal 用 `kCLLocationAccuracyHundredMeters` + `kCLDistanceFilterNone` —— 静止锁屏设备也要**持续回调**才算「进程被系统维持调度」，省电档会因定位长时间不动而回调稀疏，保活不可靠 |
| **2026-09-29** | 🔴 **更新 App ID 该发 feature 开关还是 entitlements 值**（免费账号 3001/1200 根因） | `updateFeatures` 把 `updated.entitlements = filteredEntitlements` 写进 App ID，AltSign `update`（`ALTAppleAPI+Operations.swift:345`）把 entitlements 值连同 feature 开关一起提交 `updateAppId.action` ⇒ 免费账号被 3001 拒；3001 降级清空 feature 后仍无条件 `assignAppGroups` ⇒ 1200 ✗ | SideStore `FetchProvisioningProfilesOperation.swift:233` 的 `updateFeatures` 只建 `targetFeatures: [ALTFeature: String]`（"true"/"false"），**从不设 entitlements**；App Group 由 `APG3427HIY` 开关启用 + 单独 `updateAppGroups`（assign 端点）✓ | **跟** ✓ —— `updateFeatures` 只发 feature 开关、不再写 `updated.entitlements`；`assignAppGroups` 加 `if downgraded == false` 跳过 1200；isEnabled 判据抽成 `featureEnabled` 纯函数对齐上游 |
| **2026-09-29** | 🔴 **免费账号能否用 App Group**（LiveContainer 多任务根因） | `ApplePortalSigningService.swift` 三处 `team.type == .free` 闸门把 App Groups 整条剥掉：`filteredAppIDEntitlements` 直接 `continue`、`updateFeatures` 不 toggle、`assignAppGroups` 不调用 ✗ ⇒ 免费账号签 LiveContainer 的 `application-groups` 为空 ⇒ `appGroupID` 退化为 `"Unknown"` ⇒ 多任务/内置 SideStore 不可用（真机诊断页 + 样本取证三证实锤） | SideStore `Feature.freeFeatures` 含 `.appGroups`（`APG3427HIY`）；`FetchProvisioningProfilesOperation.swift` 的 `updateFeatures`/`updateAppGroups` 对免费账号**无条件执行**；`Entitlement.freeEntitlements` 白名单也放行 appGroups ✓ | **跟** ✓ —— 放开三处闸门，免费与付费同样保留/分配 App Group；`increased-memory-limit` 维持现状（已知被 Apple 3001 拒、降级清空，非本次目标） |
| **2026-09-29** | 🔴 **`filteredAppIDEntitlements` 该保留哪些能力、App Group ID 是否要映射**（免费账号 401/402 根治） | ① 把 `increased-memory-limit` 等查不到 `ALTFeature` 的能力也塞进 `requestedEntitlements` ⇒ 描述文件不带它们 ⇒ 签后 `validateEntitlements` 必报 **401**；② App Group 的 group ID 保留**原始**值，而 `assignAppGroups` 提交、描述文件返回的却是 `bundleIDMapper.appGroupID` 映射后的 `group.<x>.seal.<teamID>` ⇒「原始」对「映射后」⇒ 必报 **402** ✗ | `Entitlement.swift:28` 定义 appGroups；SideStore `updateFeatures` 只对 `Feature.entitlement` 能映射到的能力发开关（`Entitlement.swift:224` 只映射 appGroups/interAppAudio）；`CodeSignerAPI.prepare:95-123` 以 **profile 授权集**为起点、与 app 原始 entitlements 取交集（签名器按描述文件裁剪，portal 拿不到的能力**本就写不进包**）✓ | **跟** ✓ —— `filteredAppIDEntitlements` 加 `guard ALTFeature(entitlement:) != nil else { continue }` 只保留可经门户提交的能力，并对 `.appGroups` 值经 `bundleIDMapper.appGroupID` 映射，与 `assignAppGroups` 同源一致；于是 `requestedEntitlements` 与描述文件两侧 group ID 逐字一致、非 feature 能力不再残留在期望授权集 ⇒ 401/402 两枪一并消除 |
| **2026-09-24** | 🔴 **扩展是否单独注册 App ID / 请求 profile** | 过去主 App 与每个扩展都进 Portal：多扩展 IPA 会把 Apple 网络窗口放大到 N 份 profile，且占用额外 App ID 名额 ✗ | SideStore `PipelineHandler` 的 **Keep App Extensions (Use Main Profile)** 路径：先准备主 App profile，随后直接返回，不创建扩展 profile TaskGroup；`PrepareAppExtensionBundleIDsOperation` 仍把扩展 Bundle ID 按主 ID 后缀改写；`ResignAppOperation` / `AltSign` 用同一份 profile 重签主 App 与扩展 ✓ | **跟，并设为普通 IPA 的强制默认** ✓：Seal 只向 Portal 提交主 App ID / 一份新主 profile；本地仍逐个重签所有 Bundle。没有 UI 选项，也不以旧记录推断回独立模式。**补齐 Seal 自有护栏**：每个扩展仍嵌入 profile、逐项验证证书/设备/新鲜度/entitlement；共享 profile 的 App Group 元数据同步写入扩展；签名记录键保持实际扩展 Bundle ID，避免缓存与安装前校验失配。Seal 自身暂保留独立内部路径。 |
| 2026-09-19 | **anisette 的取用时机** | `signOnce` 取一次、用一整轮 ✗ | AltStore `AppManager`：本地打补丁**之后**、第一个 Apple 请求**之前**刷新，并**显式声明依赖** | **跟** ✓ → 已修（`921fa4e`）；因 Seal 的 Apple 窗口更长（9 个 App ID × 2 次写 ✗），**加了更多刷新点**（`83084d0`） |
| 2026-09-19 | **证书轮换的撤销判据** | **必须 `sealSignerConfirmed`** ✓ + 撤销后**立刻持久化、立刻重建、成功即停** ✓ | AltStore 只看 `machineName` 前缀是否 `"AltStore"` | **不跟** ✓ —— Seal 的判据更严、顺序更谨慎 |
| **2026-09-19** | 🔴 **免费账号只有「一张」活动证书（Apple 硬限制）** | `CertificateTakeoverPolicy.swift:28` 已记录：「免费团队只有一个『活动 iOS 开发证书』槽位（Apple 硬限制，非两个）」✓ | SideStore `CertificateProvisioningFlow` 同样是「先创建、失败才撤销」—— **在免费账号上「先创建」必然 3022** ✗ | **关键约束，必须记住** ✓：<br>① **只有 1 张 ⇒「先创建」在免费账号上必然失败** ✗ ⇒ **必须先撤销** ✓；<br>② ⇒ **「撤销 → 创建」的窗口无法消除** ✗（腾槽位才能建 ✓）；<br>③ ⇒ 能做的只有：**撤销后立刻创建** ✓ + **失败给清晰说明** ✓ + **撤销前确保会话新鲜**（anisette ✓）；<br>④ ⇒ 本轮的 anisette 修复**顺带**降低了这个风险 ✓（会话过期是创建失败的主因之一 ✓） |
| **2026-09-19** | **证书的整体策略（顺序 / 谁来撤）** | **先撤销旧证书、再创建** ✗ —— 撤销成功但创建失败 ⇒ **账号变 0 张证书** ⇒ 用它签过的 App 全部打不开 ✗✗ | **SideStore `CertificateProvisioningFlow`**：<br>① 先找活跃证书/embedded 复用 ✓<br>② 否则**先尝试创建** ✓<br>③ 创建失败才进 `replaceCertificate`：候选 = `name` 含 `ios development`/`iphone developer` ✓；**弹窗让用户选** `keepExisting`（不撤，直接再试 ✓）/ `revokeSelected` ✓<br>⇒ **「先创建」⇒ 不存在「撤了没建成」的窗口** ✓✓ | **跟** ✓ —— 按用户指示「**Seal 比 SideStore 严格就去除，按 SideStore 来**」<br>⇒ 改成「**先创建；失败才处理撤销，且由用户选**」<br>⇒ **顺带消灭「0 张证书」这个灾难** ✓✓<br>**已实施 `ff718d9`** ✓（**自动撤销能力保留** ✓ —— 撞 3022 后仍自动撤销 + 重建）<br>⚠️ 那条既有守卫的文案本就写着 **`or`**（「rotate before a free-team request **or** after exact 3022」），实现却写成 `and` ✗ ⇒ 按意图更新 ✓ |
| **2026-09-26** | 🔴 **「运行中 Seal 正在用」的证书能否进轮换候选** | 1.3.17 曾在调用点加闸门「签非 Seal 时**剔除**运行中 Seal 的证书」✗ ⇒ 免费账号（只有 1 个活动槽位，而 Seal 的证书覆盖安装后**必然**丢本机私钥）**永久死锁**：签任何 App 都报 `SEAL-CERT-204b`（3022），构建 47 真机三条路径全被拦死 ✗ | SideStore `CertificateProvisioningFlow`：**先创建** → 撞 3022 → 才 `replaceCertificate`（撤销 → 再创建）；它**从不把自己排除在候选之外** ✓（Seal 没有内嵌证书，也就没有上游 `CacheSigningCertOperation` 那套自身跳过） | **跟** ✓ —— 与上游一致：**候选不排除自身，只把自身排到最后**。<br>⇒ 落地：删除闸门（`SigningCertificateRotationGate`），调用点恢复 `candidates: candidates`；安全性由**三条**保证 —— ① `rotationRank` 把 Seal 的证书排最后（`isRunningSealCertificate ⇒ 3`，普通证书 0/1/2）；② 撤销前必须发 warning 说清「Seal 将在本事务末尾重装」；③ 撤销后由 `resignAppsAffectedByCertificateRotation(includeSeal: true)` 恢复。<br>⚠️ 同族：`CertificateTakeoverPolicy` 的**规格**原写「真实签名者 A 永远不能成为撤销候选」＋单测 `fullSlotsWithOnlySignerBlocks` 断言「只剩 A 时 blocked」—— **把死锁钉成了契约**；已改为「A 排最后但仍进候选」。<br>⚠️ 变砖的真凶是**自替换安装失败**（构建 38 / 46 的 `SEAL-SELF-109`），不是撤销本身 ⇒ 修错了环节。 |
| **2026-09-19** | **扩展的 App ID 准备顺序** | 主 App **排最前** ✓（`ApplePortalAppIDResolver.preparationOrder`）；扩展**串行**、且每请求**节流 0.4 秒**（`AppleRequestThrottle`）✗ | SideStore `FetchProvisioningProfilesOperation`：<br>① **主 App 先准备** ✓（`provisionAndFetchProfile(for: targetAppBundle, parentAppBundle: nil)`，在扩展之前）<br>② 扩展用 **`withThrowingTaskGroup` 并发** ✓<br>③ **没有节流** ✓<br>（`PrepareAppExtensionBundleIDsOperation` 只做「扩展 BundleID 跟着主 profile 改写」✓，不涉及注册顺序） | **一半一致、一半已定** ✓：<br>① **主 App 先 = 上游一致** ✓ ⇒ **不用改** ✓；<br>② **串行 + 节流 vs 并发无节流** ⇒ **暂不跟并发** ✓（2026-09-22 定）：节流是为「1100 短时频率限制」加的，先收集「无 1100」的大包样本再评估 ✓<br>（并发能**缩短 Apple 窗口** ⇒ 对 anisette 寿命有利 ✓，条件成熟再上 ✓） |
| **2026-09-19** | **证书「有效性」的判据** | **本机有私钥 + 剩余有效期 > 7 天** ✓（`SigningCertificateMaterialPolicy` / `CertificateTakeoverPolicy`） | SideStore `VerifyCertificateOperation`：先看证书在不在 **portal 列表**里 ✓，不在才退到 **OCSP** 校验 ✓ | **保留 Seal 的判据** ✓ —— 两者**目的不同**：SideStore 问「这张证书还有效吗」（可否**继续用**）✓；Seal 问「这张证书够不够签**满 7 天**」✓<br>⚠️ **7 天那条不是「多余的严格」** ✗ —— 只判「当下未过期」会把**次日到期**的证书签进新包 ⇒ iOS 判「尚未验证」**闪退** ✗（`AGENTS.md` 第 3 节有记载 ✓）<br>⇒ 按判据属于「**更完整/防缺陷**」⇒ **保留** ✓（不是「更严格」✗）|
| **2026-09-19** | **描述文件批量安装** | **不逐个装 profile** ✗ —— 走 `installPushedIpa` / `install(ipaData:)`（**profile 随 IPA 一起进设备** ✓） | SideStore 的 `InjectBatchProfilesOperation` + `addPendingProfileBatch` **只在 `isCellularRefreshGroup` 时触发** ✗ —— 那是**蜂窝网络下批量续签**的场景，目的是**少切几次数据网络**（`turnOffDataIfNeeded` ✓） | **不用跟** ✓ —— **Seal 里没有「蜂窝」这个概念** ✓（grep 为空 ✓），也没有对应场景；而且两边装 profile 的路径本来就不同（Seal 随 IPA 装 ✓） |
| **2026-09-22** | **profile-only 的 App ID 能力更新与提速** | profile-only 复用完整签名的 `provisioningProfiles`：读取既有 App ID、更新能力、逐份申请 profile；真机日志显示 Apple 返回的 `features` 持续为空，4 目标 App 约 24–55 秒 | SideStore `FetchProvisioningProfilesOperation` 同样始终 `registerAppID → updateFeatures → updateAppGroups → downloadProvisioningProfile`；没有“直接跳过能力更新”的 profile-only 分支 | **不跟“盲跳过能力更新”** ✓：远端空 `features` 不能证明能力已一致，跳过会静默丢 entitlement。继续保留串行与节流，先收集无 1100 的大包样本再评估并发。旧规则（已由 2026-10-19 覆盖）：远端缺失 App ID 时曾拒绝新建；现转标准 App ID 准备流程，由 Apple 对实际注册额度裁决，不因“续签”入口额外预拦。<br>⚠️ **已由 2026-09-29 推翻**（1.3.41）：`renewalProvisioningProfiles` 续签专用路径**跳过了** register/updateFeatures/updateAppGroups —— 但**不是「盲跳过」**：安全兜底改为 `validateEntitlements` 对「新描述文件 vs 旧描述文件实授权限」逐键对账（`valuesManagedBySigner` 白名单外的键缺了/值变了报 401/402 引导完整重签），不再依赖「远端 features 回填」这种无证明的取证，故「跳过会静默丢 entitlement」的顾虑不再成立。 |
| **2026-09-19** | **会话过期（1100）的重试与退避** | `withSessionRecovery`：退避重试 + 重建会话 ✓ | **两个上游都完全不处理** ✗ —— `AltSign` 里没有 1100/retry/backoff/sessionExpired 任何一处 ✓；`SideStore` 里唯一的 "1100" 是个**端口号** ✓ | **保留** ✓ —— **上游「没有」≠「更好」** ✗：上游把会话过期完全交给**用户手动重试** ✗，而 Seal 自动恢复是**必要的健壮性** ✓（今天的 1100 就是证据 ✓） |
| **2026-09-19** | 🔴 **签大包的内存峰值** | **整块读 + 原地改（COW 复制）⇒ 峰值 2×** ✗<br>真机 `JetsamEvent`：Seal `rpages 129697 × 16KB = **2.11 GB**` ⇒ 被杀 ✓ | **`CodeSignKit`（SideStore 用的签名器）**：<br>① `MachOParser.swift:154,157` **`Data(contentsOf:…, options: .mappedIfSafe)`**（mmap 读，0 内存 ✓）<br>② `MachOSigner.swift:301` **`workingData.subdata(in: 0..<codeLimit)`**（复制出新 Data 再改，1× ✓）<br>⇒ **全程只有 1 份** ✓<br>⚠️ **上游也没有流式** ✗（`InputStream`/`FileHandle(forWriting` 全空 ✓）⇒ 说明 **1× 就够** ✓ | **跟** ✓ 已实施 `db2463a` —— 把 `BundleSigner` 的 `input` 与 `var executable` 改成 mmap 读 ✓ |
| **2026-09-19** | 🔴🔴 **mmap 的统一判据**（今天所有纠结的答案 ✓） | — | — | **不是「哪里该用 mmap」，而是「这份 Data 会不会被原地写」** ✓<br>· **只读 ⇒ mmap 安全** ✓（签名器 input/executable ✓ / `readEntitlementsXML` ✓ / `inspectMachO` ✓ / 缓存条目 ✓）<br>· **原地写 ⇒ 必须整块读** ✓（`SigningWorkspace.rewriteExecutablePathReferences` ✓ —— R49 钉住 ✓）<br>⚠️ 违反它的后果：**SIGBUS 崩溃** ✗（构建 160 ✓） |
| **2026-09-19** | **`ALTAppleAPISession` 与 anisette 的关系** | 认证时建会话，之后**替换/重建**它来更新 anisette ✓ | `AltSign` 的 `authenticate(... anisetteData: ALTAnisetteData ...)` 把 anisette 当**入参** ✓；`ALTAppleAPISession(dsid:authToken:anisetteData:xcodeVersion:)` 在**认证那一刻**建会话 ✓ ⇒ **库不管 anisette 的生命周期** ✗ | **已跟** ✓ —— `anisetteData` 只是会话的**一个字段**，调用方必须在**每次 Apple 工作前**替换它 ✓（AltStore 的做法：`session?.anisetteData = anisetteData` ✓）|

| **2026-09-19** | 🔴🔴 **整个签名器（内核 ＋ 重签层）** | `Vendor/rork-sign` ＋ Seal 自写的 `RorkAppSigner` ✗ | **`SideSign` → `CodeSignKit`**（SideStore 在手机上签大包用的就是它 ✓） | **跟** ✓ —— 用户死命令「**签名器不一样你就换啊**」⇒ 整个换掉 ✓（详见**第九节** ✓）<br>⚠️ 代价：签名缓存 ✗、逐 bundle 诊断 ✗、FairPlay 补丁 ✗（**三个已知风险** ✓） |
| **2026-09-20/21** | 🔴 **配对助手该生成「哪种」配对文件** | 覆盖层把上游的「配对类型」单选**删掉了** ✗ ⇒ 只剩硬编码默认值 `PairingMode::RemotePairing` ⇒ **iOS 17.0–17.3.1 的设备必然生成失败** ✗，且界面不说原因 ✗ | `idevice_pair` **README（固定版 0.1.14 也一样）**：*"RPPairing for **iOS 17.4+**, Lockdown for older verions"*；上游界面用 `radio_value` **让用户自己选** ✓ | **跟** ✓ —— 判据照上游，但按 Seal 的极简 UI **不做单选**，按设备版本自动选：**< 17.4 ⇒ Lockdown** / **≥ 17.4 ⇒ RemotePairing**。版本未知时禁用生成，不能把不确定设备送进远程配对。另补齐 Lockdown 端到端前提：导入必须含完整 pair-verify 身份；启动前重定向 usbmuxd；安装/续签走 AFC + installation_proxy，不能误走 RSD 合并入口。<br>**根因**：iOS **17.4 才引入 `CoreDeviceProxy`** ✓（上游 README ＋ pymobiledevice3 文档双向印证 ✓）⇒ 17.0–17.3.1 在 USB 上引导不了远程配对 ✗ |

| **2026-09-21** | 🔴 **Lockdown 配对文件的字段（助手生成 ↔ Seal 校验）** | 新增完整性校验 `PairingStore.isCompleteLockdownPairing`：要求 **7 个键** —— `UDID`/`HostID`/`SystemBUID` 为 `String`，`HostCertificate`/`HostPrivateKey`/`RootCertificate`/`RootPrivateKey` 为 `Data` ✓ | 生成侧 = `idevice_pair` @ `e3abb34` → **`idevice` crate 0.1.61**：`PairingFile::serialize()` → `RawPairingFile`，键名由 **`#[serde(rename_all = "PascalCase")]` 派生**（`SystemBUID`/`HostID`/`UDID`/`WiFiMACAddress` 另用显式 `rename`）；四份证书/私钥声明为 plist **`Data`** ✓。与 `Vendor/DeviceSupport/libimobiledevice`（`userpref.h` 的 `USERPREF_*_KEY` ＋ `lockdown.c` 的 `plist_new_data`）标准 pair record 一致 ✓ | **一致 ⇒ 不用改** ✓ —— 键名**逐字相同**、类型匹配（3 String ＋ 4 Data）、`UDID` 由助手显式赋 `Some(dev.udid)` 不会缺 ✓ ⇒ **导入校验不会误拒**。<br>⚠️ **查法教训**：直接 `grep HostCertificate` 在上游源码里**命中为 0** ✗ —— 键名是 serde 从字段名派生的，不是字面量。**「grep 不到」≠「不存在」**，要读 serde 属性才对 ✓（同族：Seal 自己的中文文案常写成 `\u{...}`，grep 中文同样会零命中 ✓） |

| **2026-09-24** | 🔴 **撤销旧证书后「自动重签受影响应用」的判据** | 过滤器要求 `candidate.accountID == accountID` ✗ ⇒ 与「本机无私钥」（必须**删过**账号）**互斥** ⇒ 恢复**从未执行过** ✗（构建 33 连续两轮真机「自动续签 0 个」实证）；且两处调用点都在**成功路径**上、撤销记录又是**局部量** ⇒ 后续失败时后果**无人负责** ✗ | **AltStore / SideStore 都没有这个能力** ✗ —— 上游的 `UpdateAppCertificateOperation` / `VerifyCertificateOperation` / `CacheSigningCertOperation` 只管「证书本身要不要换」，撤销后**不会回头重签已装应用**（用户得自己逐个重装） | **不跟** ✓ —— 这是 **Seal 独有的保护**（撤销会让用它的 App **立刻打不开**，自动重签是必需的补偿）。本轮修的是 Seal **自己的判据失效**：<br>① 判据只留**证书序列号**（全局唯一）＋安装态＋`includeSeal`＋`excludingAppID`，**去掉 `accountID`**；<br>② 恢复子流程回传**真实恢复结果**，三条出口（`ImportFailure` / 意外错误 / 取消）统一算出「谁还没恢复」、写 `SEAL-CERT-240`、把后果写进用户可见的 `reason`（**保留原 code / recovery**，否则按钮动作会被换掉）。<br>⚠️ 刻意**不自动补跑恢复**：失败多半意味着通道不可用，此刻重签只会再失败一次、把真因埋掉。<br>⚠️ 另一条独立约束见 `docs/upstream-alignment.md` 上行「免费账号只有一张活动证书」——「撤销 → 创建」的窗口无法消除，所以「撤销后必须有人负责」不是可选项。 |

| **2026-09-24** | 🔴 **续签时用哪个账号 / 记录里的账号失效了怎么办** | 每个应用记录 `accountID` ＋ `signingTeamID`（可以「钉住当初签它的那个账号」✓）；但 `deleteAccount` **刻意保留**绑定 ⇒ 删账号后 `accountID` 变成**悬空 UUID（非 `nil`）**，而三处续签入口都**直接采用**它 ✗ ⇒ 除 Seal 自己（`SelfAppRegistrar` 每次启动回补 Team/账号）外**全部无法续签** ✗；界面还显示「未记录·自动选择」，与行为**正好相反** ✗；失败出口**一行日志都不写** ✗ | **AltStore / SideStore 根本没有「应用 ↔ 账号」关系** ✗ —— `InstalledApp` 模型里没有 account 字段（只有 `signingCertificateURL`）；账号侧只有一个**全局** `Account.isActiveAccount`（只在 `SignInOperation` 登录时置位、其余清空），签名证书也**全局**存在 Keychain（`signingCertificate` / `signingCertificatePrivateKey` / `signingCertificateSerialNumber`）⇒ 续签时**不存在「按应用解析账号」这一步** ⇒ **压根没有悬空引用这类故障** ✓<br>代价：**无法按应用钉住账号，也不会拒绝换 Team** ✗（`activeTeam` 只是个全局标记） | **不跟** ✓ —— Seal 的「按应用绑定账号」属于**更完整**那一类（同 Team 才能保证 Bundle ID 前缀 / Keychain 访问组 / App Group 不变），必须保留；本轮修的是它**自己的判据失效**：<br>① 记录里的账号**必须真的存在于账号库**，否则不再直接采用；<br>② 失效时按 `signingTeamID`（大小写 / 首尾空白不敏感）在**可选**账号里找**同 Team** 的替代 —— 粒度与上游 `activeTeam` 一致，但**限定在同一 Team 内** ✓；<br>③ 有 Team 信息却匹配不上 ⇒ **拒绝并说明原因**（绝不静默换 Team）；只有旧数据**完全没有** Team 信息时才退回「传入账号 / 第一个可选账号」；<br>④ 失败按原因**分码**（`SEAL-AUTH-104f` 需重新验证 / `SEAL-AUTH-104g` 原账号已删除且无同 Team 账号）并**逐条留痕**（原来零日志）；<br>⑤ 界面文案改走**同一个判据**，失效状态用告警色。<br>⚠️ 顺带统一一处不一致：旧实现「按 Team 匹配」**只给 `isSeal` 开小灶**，而风险与判据对所有应用完全相同 ⇒ 现在对所有应用生效。 |

| **2026-09-25** | 🔴 **Seal 自身续签要不要重新安装自己** | 准入判据第一句按**身份**排除 Seal（`guard app.isSeal == false else { … .sealSelfReplacement }`）⇒ Seal 续签**永远**走完整重签 + 自替换安装 ⇒ 进程被系统换掉 ⇒ 批量续签队列项留在 `running` 变成未知（`SEAL-RENEW-007`）、自替换安装报 `SEAL-SELF-109`（构建 44 真机，同一轮连报两次）✗ | `PipelineStepDefinition.refresh` 只有 `fetchProvisioningProfiles` / `cacheResignedMetadata` / `refreshApp` **三步，不含重签、不含安装**；`RefreshAppOperation` 对每个目标只做 `installProvisioningProfiles(_:)`（misagent 注入描述文件），**对 SideStore 自己同样如此**；自替换（`handleSelfReinstallation`）只出现在 install / update / resign 管线里 ✓ | **跟** ✓（2026-09-25 实施）—— 删掉身份豁免与只为它存在的 `FullResignReason.sealSelfReplacement`；**安全边界不放松**：记录不完整（缺已装产物 / 缺签名身份 / 缺目标记录）时照旧回落完整重签。<br>**同时修掉下游的旧假定**（否则只是「改了一半」）：`RenewalCoordinator` 结算原按 `updated.isSeal` **无条件**「不计成功、等新进程核验」⇒ 快路径成功后仍会变回 `SEAL-RENEW-007`；改为按**实际路径** `currentRenewalExecutionPath != .profileOnly` 判断（信号缺失时退回保守行为）。守卫 **R82**（7 断言 + 8 变异）。 |

| **2026-09-26** | 🔴 **「不打开 App 的后台自动续签」（后台保活 ＋ 快捷指令触发）** | 1.3.21 及更早**三层全都没有** ✗：全仓 `Seal/` 下 `BGTaskScheduler` / `AppIntent` / `SiriKit` / `Shortcuts` / `UIBackgroundModes` **零命中**；唯一的「后台保活」是 `UIApplication.beginBackgroundTask`（约 30 秒、一次性，`SigningCoordinator.swift:306-320` / `:1813-1821`），**只在已经在前台发起的续签里兜底**，没有任何东西能让 App 在后台长期活着 ✗ | **SideStore 三层都在**（2026-09-26 逐行核实）：<br>① 保活 `SideStore/Core/BackgroundServices/BackgroundAudioService.swift` —— `setCategory(.playback, options: [.mixWithOthers])`（`:49`）＋ **运行时生成静音 WAV** `generateSilentWAV()`（`:53` / `:120-146`，8000 Hz 单声道 16 bit 1 秒纯 0）＋ `numberOfLoops = -1`（`:55`）＋ **`volume = 0.01` 而不是 0**（`:56`）＋ **中断恢复**（`:79-98`，`interruptionNotification` 的 `.ended` ⇒ `setActive(true)` ＋ `play()`）✓；备选 `BackgroundLocationService`（需「始终允许定位」）✗；`Info.plist` 声明 `audio`/`fetch`/`location`/`remote-notification`（`upstream/SideStore/AltStore/Info.plist:230-235`）✓<br>② 触发 `AppIntent` ＋ `AppShortcutsProvider`（`AppShortcuts.swift:12-36`）＋ 旧式 background fetch（`AppDelegate.swift:408`）✓；后台窗口只有约 30 秒，上游把 deadline 硬编码成 **27 秒**（`RefreshAllAppsIntent.swift:145`），超时就 `requestToContinueInForeground()` ✓<br>③ 网络：`MinimuxerWrapper.swift:196-200` 明写**蜂窝刷新 ＋ WireGuard 不行**（iOS 会在关蜂窝时暂停隧道）✓ | **跟** ✓（2026-09-26 实施，1.3.22）—— 三层照上游做：**① 保活**（`BackgroundKeepAliveService`：运行时生成静音 WAV、无限循环、`volume = 0.01`、中断恢复；`project.yml` 声明 `UIBackgroundModes: [audio]`）＋ **② 触发**（`RefreshAllAppsIntent`，`openAppWhenRun = false` ＋ `SealAppShortcuts`）＋ **③ 网络**沿用现成的 LocalDevVPN（`LocalDevVPNOnDemandActivator.probeTunnel()` 的注释说明「探测顺带拉起 VPN」）。<br>**两处刻意不照抄**：① **不加 `fetch`** —— 上游用旧式 background fetch（`AppDelegate.performFetchWithCompletionHandler`），而 Seal **还没有 AppDelegate** ⇒ 声明了不处理只会让系统白唤醒、并让排查时误以为有这条路径（要加时「声明 ＋ 处理回调」两件事一起做）；② **不用 `ForegroundContinuableIntent`** —— 它**已被 Apple 废弃**（官方改用 `supportedModes` 的 `.foreground(.dynamic)`）。<br>**Seal 侧另有的约束**：`SealAppEnvironment` 只允许**读**容器（第二个 `AppContainer.live()` 会造出第二份 CoreData store 与安装通道实例，绕过 `OperationCoordinator` 的单飞闸门，见 R05）；触发层必须**复用** `AppsViewModel.refreshAll()`，不得另起一套。守卫 **R90**（13 断言 ＋ 13 变异）。<br>⚠️ **上游自己承认做不到 100% 无人值守**（`AppDelegate.swift:419` 通知原文 *"The more you open SideStore, the more chances it's given to refresh apps in the background."*）⇒ **不向用户承诺「装完永远不用碰」**，真实目标是压低「必须手动打开」的频率 ✓ |

| **2026-09-26** | 🔴 **签名 / 续签的「白做功」**（首签 165 秒、续签快路径 44 秒里有多少是纯浪费） | ① 签名器把「量尺寸」与「真签名」都做成**全量**：Pass 1 先造一份和二进制一样大的全零缓冲、再逐页哈希一遍（**结果只用来取长度** ✗）；页哈希**每页复制一份**再算；签名输入**整块读**；证书 `.p12` **每次访问重解**（一个 33 二进制的包约 99 次 PBKDF2 ✗）。<br>② Seal 侧：分块扫描**每块复制 256 KB** 再搜（抖音全树 1.46 GB 白搬 ✗）；打包**一律 deflate**（png / jpg / mp4 / `Assets.car` 再压一遍几乎不变小 ✗）；**profile-only 续签照样做「瘦身 arm64e」与「ESign 布局归一化」**（后者在根目录有 `.framework` 时要**遍历全树**，抖音实测 30–35 秒 ✗ —— 而这条快路径**根本不产出新 IPA** ✗）。<br>③ 同一份「打包」规则有**两份实现**（`SigningWorkspace.package` 与 `SelfAppRegistrar` 各一份 `zipItem` ✗） | **上游也没有这些优化** ✗（2026-09-26 逐处核实）：`CodeSignKit` 的 Pass 1 就是 `Data(count: codeLimit)` ＋ `build()`；`CMSSigner.leafCertificate` 是计算属性、`sign()` 各自 `try PKCS12Parser(...)`；`CodeSigner` 用 `Data(contentsOf:)` 整块读。<br>打包侧：`FileManager+ZIP.swift` 的 `zipItem` 把**同一个** `compressionMethod` 透传给每个条目（上游默认 `.none` ＝ 完全不压 ✗），且 `Archive.addEntry` **没有**「压完更大就退回 store」的回退。<br>续签侧：SideStore 的 `PipelineStepDefinition.refresh` **压根不解包**（`fetchProvisioningProfiles` → `cacheResignedMetadata` → `refreshApp`，见上一行）⇒ **不存在**这一步浪费 | **不跟（上游也没有）⇒ 本仓自研** ✓（2026-09-26 实施，1.3.23）。<br>**改 `Vendor/CodeSignKit` 的 6 处**（逐处清单见 [`docs/upstream/codesignkit-perf-1.3.23.md`](upstream/codesignkit-perf-1.3.23.md)）：Pass 1 只算尺寸（新增 `CodeDirectoryBuilder.size()`，与 `build()` 共用 `layout()`）、页哈希零拷贝、追加 SuperBlob 前 `reserveCapacity`、签名输入 `.mappedIfSafe`、PKCS#12 实例级缓存。<br>**改 Seal 自己那层**：`containsBytes` 零拷贝（`bufferContains`，保留跨块 overlap 与 `memmove`）、打包**逐条目**选压缩方法、`SigningWorkspace.writeIPA` 收成**唯一**打包实现（`SelfAppRegistrar` 复用）、`prepare(purpose: .layoutOnly)` 让 profile-only 续签跳过瘦身与归一化。<br>⚠️ **安全边界一处都不放松**：`layoutOnly` 只跳「不碰 `Info.plist` / entitlements / 扩展集合」的两步（守卫 R91⑨b 钉住开关只许包住这两处）；压缩只对**已压过**的类型改 store，未压过的一律照旧 deflate。<br>⚠️ 这 6 处对上游**向后兼容**（只新增了一个 `public func size()`）⇒ 后续可给上游提 PR ✓。守卫 **R91**（13 断言 + 18 变异） |

| **2026-09-26** | 🔴 **后台触发时「设备通道还没就绪」怎么办**（构建 53 真机：快捷指令在后台触发后**逐项** `Minimuxer.MinimuxerError 1`＝`NoConnection` 全失败，而同构建几分钟前**前台手动续签 2/2 成功**） | 1.3.23 及更早：触发层**记一条 `SEAL-BACKGROUND-006` 就直接点火** ✗（不检查通道）；`RenewalCoordinator.isRetryable` 只认 `SEAL-NET-*` 与 `AppleServiceFailurePolicy.isNetworkError` ⇒ **通道类失败一次即弃** ✗；且 `SEAL-SIGN-500` / `SEAL-INSTALL-500` / `SEAL-SELF-109` 的 reason 是固定文案「技术信息已写入脱敏日志」，而**全仓没有任何地方记录那个原始 error**（`grep -rn "technicalDetail\|rawError\|underlyingError"` = 0 命中）⇒ **单应用续签失败时根因在导出日志里根本不存在** ✗ | `BackgroundRefreshAppsOperation.execute()`（`upstream/SideStore/SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift:56-99`）：① 先 `executePreconditionCheck`；② 需要时 `startEMProxy()`；③ **固定 `Task.sleep(1 秒)`** 后直接 `refresh(...)`（注释自述目的是「给发现 AltServer / 让别的进程回 `requestAppState` 留时间」）✗；④ 失败 ⇒ `scheduleFinishedRefreshingNotification(for: .failure(error))` ＋ 直接 `throw` —— 该文件与 `RefreshAppOperation.swift` 里 `retry` / `backoff` **零命中** ✗ | **不跟** ✓（2026-09-26 实施，1.3.24）—— 上游那个「固定睡 1 秒」是**时间估计**、不是就绪判据（Seal 真机上通道恢复要 ≈3–20 秒，睡 1 秒必踩空）⇒ 改成**等到真就绪**：`installChannel.start()`（900 秒成功缓存 ＋ 单飞合并并发启动）＋ 成功/超时都留痕（`SEAL-BACKGROUND-007/008/009`）。⚠️ **等不到也照常点火**是刻意的：宁可让它试一次（失败项还有重试兜底），也不要整轮跳过让用户看到「后台续签什么都没发生」。<br>**补「通道瞬时错误」这一类可重试**：新增纯函数 `DeviceChannelTransientPolicy`，把 `Minimuxer.MinimuxerError` 的 `0`(`NoDevice`) / `1`(`NoConnection`) **显式列为可重试**（按序号判，因为 `SealTests` target 看不到 `Minimuxer`）并给 **8 秒**起步退避（比网络的 2 秒长 —— 通道恢复是秒级），**刻意不含 `2`(`PairingFile`)**（配对文件失效重试多少次都一样）。判定**必须排在网络判定之前**（通道错误的 domain 与网络错误不同，但顺序写反会让分支永远走不到）。<br>**失败可观测**：上述三个码的 reason 统一追加 `[错误域 错误码]`（对齐 `RenewalCoordinator.normalize` 与 `AppMaintenanceJob:289` 早就有的写法）—— 在**没有落点**的地方写「技术信息已写入脱敏日志」等于骗下一个人 ✗。守卫 **R92**（9 断言 ＋ 15 变异）。 |

| **2026-09-27** | 🔴 **RemotePairing 服务端口是否固定**（真机：LocalDevVPN 通、隧道也通，但续签 / 安装**始终**连不上设备，重试多少轮都一样） | Seal 把端口**硬编码**成 `49152`（`MuxerConstants.rsdPort`），Rust 侧 `SocketAddrV4::new(Ipv4Addr::new(10, 7, 0, 1), 49152)` 写死 ✗ ⇒ 设备侧 `_remotepairing._tcp` 守护进程换端口后，就变成「隧道通、这个端口不通」，每一轮重试都撞同一个死端口 ✗ | **SideStore `MinimuxerWrapper`**：`isRetriableRemotePairingError` 判定失败可重试后 → `resolveDiscoveredRemotePairingPortThrottled`（**Bonjour 重查 `_remotepairing._tcp` 端口**，带节流）→ 端口变了就换 → **重试一次**；服务类型常量在 `MinimuxerConstants`（`_remotepairing._tcp` / `-pairable-host` / `-manual-pairing`）✓ | **跟** ✓（2026-09-27 实施，1.3.27）—— 按同一机制对齐：新增纯函数 `RemotePairingPortPolicy`（**只在「端口不对同义」的那一类失败上重查**：就绪失败码 `SEAL-INSTALL-710`，或 `connection refused` / `no route to host` / `connection timed out` 这类**端口层**原文；**显式集合**，不用数字区间 —— 否则 `709`「安全握手未完成」也会被算进来）＋ `RemotePairingPortDiscovery`（`NWConnection` 解析端口；2026-11-28 将已配对设备的重查收窄为 `_remotepairing._tcp`，避免配对向导的登记服务端口抢占已配对会话。保留 `project.yml` 的三个 `NSBonjourServices` 声明）＋ 通道在**两处**接线（诊断失败后 / 安装失败后，且换端口**赶在 `reset()` 之前**）＋ **发现到不同端口才采纳**（同步给 Rust 侧并作废按旧端口建的 RSD 缓存），留痕 `SEAL-VPN-004`。<br>**一处刻意不同**：Seal 只取**端口**、不取主机 —— RSD 对端固定是 LocalDevVPN 网关 `10.7.0.1`，只有端口是变量；上游连的是发现到的主机。守卫 **R95**（6 断言 ＋ 10 变异）。 |

| **2026-09-27** | 🔴 **「设备通道瞬时失败」在单应用续签路径上要不要重试**（真机：自替换后新进程自动续签 Seal，先 `SEAL-PROFILE-363`、约 30 秒后硬失败 `[SEAL-SIGN-500] MinimuxerError 1`＝`NoConnection`） | 批量 / 后台续签走 `RenewalCoordinator` + `DeviceChannelTransientPolicy`（同一份词表 ＋ 8 秒退避）⇒ 通道抖动能自愈；**单应用**走 `AppsViewModel.startSigning → runSigning`，**没有**任何重试，`signAndInstall` 的异常**直接抛给用户** ⇒ 同一个抖动，批量自愈、单签整轮白做 ✗。且底层裸 `MinimuxerError` 一律包成 `SEAL-SIGN-500`「未预期错误」，**既无下一步动作、也看不出是通道问题** ✗ | **上游根本没有「重试」这个概念** ✗ —— `RefreshAppOperation.swift` / `BackgroundRefreshAppsOperation.swift` 里 `retry` / `backoff` **零命中**（失败即 `throw`）；SideStore 把重试完全交给用户手动再点一次 | **不跟（上游没有）⇒ 本仓自有机制补齐到单签路径** ✓（2026-09-27 实施，1.3.28）。不是新造一套：把 `DeviceChannelTransientPolicy` 从「批量专用」提为**共用** —— `singleAppMaxAttempts`（= 3，与批量 `maxAttempts` 一致）、`shouldRetry(afterAttempt:maxAttempts:error:)`、`retryDelayNanoseconds(forAttempt:)`（8 秒 × 尝试序号）、`requiresChannelResetBeforeRetry(_:)`（通道类先 `reset()` 拆死会话；描述文件超时类只清熔断，交给 `renewProfilesOnly` 的污染闸门自己 reset + start）全部是**纯函数**；`runSigning` 的调用抽进 `signWithChannelRetry(...)`，留痕 `SEAL-SIGN-503`。失败归类抽成 `nonisolated static signingFailure(for:)`（可单测）：通道类给**带码可引导**的 `SEAL-SIGN-504`（跳 LocalDevVPN 设置页），其余才是 `SEAL-SIGN-500`。守卫 **R96**（4 断言 ＋ 9 变异）。 |

| **2026-09-28** | 🔴 **批量续签的重试要不要先恢复设备通道**（真机：快捷指令后台触发与手动续签整轮全失败，日志里同一项重试多次仍撞同一个 `NoConnection`） | 批量的重试循环只 `Task.sleep` 后 `continue`，**不恢复设备通道** ✗ ⇒ `MinimuxerInstallChannel.start()` 的 900 秒成功缓存把已被隧道抖动顶掉的**同一个**死会话原样还回来 ⇒ 「重试三次全失败、用户以为续签坏了」✗。而单签路径（2026-09-27 刚补）会 `reset()` —— 两条链路**各写一份**，必然漂移（本仓反复踩过的「两张表同源」坑）✗ | **上游没有重试、也没有「会话缓存」这套** ✗ —— SideStore 每次 `refresh` 都重新走 `MinimuxerWrapper` 的发现/连接，不存在「900 秒缓存还回死会话」这一类问题 | **不跟（上游没有）⇒ 把恢复动作收敛成唯一一份** ✓（2026-09-28 实施，1.3.29）。新增 `SigningCoordinator.prepareInstallChannelForRetry(after:)`：判据仍是纯函数 `DeviceChannelTransientPolicy.requiresChannelResetBeforeRetry`（通道类 ⇒ `reset()`；描述文件超时类 ⇒ 只清熔断），单签（`AppsViewModel.signWithChannelRetry`）与批量（`RenewalCoordinator.process`）**都调它**；批量只在**通道类**失败时动通道（Apple 网络错误的通道本来是好的），并留痕 `SEAL-RENEW-503`（这条链路在后台跑、界面无输出，日志是唯一证据）。守卫 **R97**（3 断言 ＋ 2 变异）。<br>**同日同批另修四处（非上游对照项）**：R98 安装失败取词与终端判定同源（`installationFailure` 改用 `errorDetail`，否则 `ImportFailure` 只经 `NSError` 桥接拿到 `title`、`No space left` 等设备原文全丢）；R99 `DeviceProfileCleaner` 的 dump 目录枚举失败 fail closed（不得退化成空清单、与「设备上确实没有」同形）；R100 日志 `exportText()`（镜像到 Documents 的 `Seal-log.txt`）也过脱敏；R101 已安装列表 / 签名历史的剩余天数改**四舍五入**（免费 profile 恰好 7 天，刚签完读到的 6.99 天向下取整会显示「6天」），且天数颜色与显示数字**同源**（`days <= 3`）。守卫 **R98–R101**。 |

| **2026-09-28** | 🔴 **2026-09-27 那条端口自愈在真机上为什么**没生效**（用户：Wi-Fi 与 LocalDevVPN **都连了**，签名 / 续签 / 配对校验仍失败，报 `SEAL-INSTALL-708`「设备未响应」） | 1.3.27 的端口自愈**只接在两处**（`startOnce` 诊断失败后 / 安装失败后），两条都够不到：① `readyDeviceIdentifier()` 用**裸 `isReady()`** ⇒ `.tunnelUnreachable` 原因被丢光 ⇒ `lastDiscoveryDetail` 恒空 ⇒ 最终失败落到 `discoveryFailure(tunnelReachable: true, detail: nil)` ⇒ 归成 **708** ⇒ 自愈只认 **710**（`RemotePairingPortPolicy.reprobeFailureCodes`）**永不触发** ✗；② 配对校验路径（`SettingsViewModel.runInstallChannelCheck`）**直接调 `diagnose()`、不走 `start()`** ⇒ 连 `startOnce` 的外层那次重试都没有 ✗ | **上游 SideStore 的做法本身没问题**（`MinimuxerWrapper.isRetriableRemotePairingError` → 重查端口 → 重试一次 ✓）—— 症结在 Seal **没把「就绪原因」接进这条判据**：上游的就绪判据自带 `Result<Bool, MinimuxerError>`，失败原因天然可用 ✓ | **跟** ✓（2026-09-28 实施，1.3.29 续）—— ① 新增 `lastReadinessIssueRaw`；`readyDeviceIdentifier()` 用 `readinessVerdict()` 替换裸 `isReady()`（判定**完全等价** `readyVerdict().isReady == ready()`，只多出原因）；② `diagnose()` 诊断循环内接一次端口重查（`readinessFailure` → `shouldReprobe(failureCode:)` → `reprobeRemotePairingPortIfNeeded`），**让配对校验路径也能自愈**；③ 拿不到设备标识的最终失败据就绪原因归码（710 而非 708），隧道本身不可达时保持 701 / 708。判据复用唯一那份表，不在通道里再抄一张。守卫 **R104**（4 断言 ＋ 4 变异）。 |

| **2026-09-28** | 🔴 **钥匙串条目的可访问性等级**（真机：锁屏下用快捷指令续签，日志说成功、抽屉全红，日志只剩一句 `Seal.KeychainError 1`） | `KeychainVault`（账号密钥）与 `KeychainAnisetteProvisioningStore`（anisette）都写 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` ✗ ⇒ **锁屏下读不到**。而不打开 App 的续签由快捷指令在**锁屏**时冷启动触发（`RefreshAllAppsIntent.openAppWhenRun = false`），这条链路**每次都现读钥匙串**（`SigningCoordinator.signAndInstall` 进来就 `keychain.load(accountID:)`；每次 Apple 请求都要 anisette），进程里没有任何内存缓存 ⇒ 抛 `KeychainError` ⇒ `RenewalCoordinator.isRetryable` 不认 ⇒ 不重试、直接失败 ✗ | **AltStore/SideStore `Keychain.swift`（`ss-clone/AltStore/Core/Components/Keychain.swift:47-49`，逐行核实）**：`KeychainAccess.Keychain(service:)` 用 **`.accessibility(.afterFirstUnlock)` ＋ `.synchronizable(true)`** ⇒ 锁屏可读 ✓ | **跟「可访问性」这一半，不跟「同步」那一半** ✓（2026-09-28 实施，1.3.31）。<br>① 改用 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`；<br>② **保留 `ThisDeviceOnly`** —— 上游的 `synchronizable(true)` 是为了让它自己的 App 与 App Extension 共享账号，而 Seal 的**死命令是「禁止证书导入/导出」**（AGENTS.md §4）⇒ 口令与私钥**不随 iCloud 钥匙串同步**；<br>③ **上游没有迁移**（它一直就是这个值，不存在老条目）⇒ 这半是 **Seal 自有**：`KeychainAccessibilityMigrator` 一次性把升级前的 `WhenUnlocked` 条目改成目标值（改写入常量只影响**新写入**的条目，而 profile-only 续签**根本不写钥匙串**，老设备会一直是旧值 ✗）；<br>④ 顺带把 `KeychainError` 的 `CustomNSError` 补上（上游用 `try?` 吞错误，Seal 必须能分辨「设备锁定」与「条目不存在」）。守卫 **R106**（5 断言 ＋ 7 变异）。 |

| **2026-09-28** | 🔴 **快捷指令后台续签结束后「发不发系统通知、发什么」**（真机：全失败那一轮「共 3，成功 0，失败 3」什么都没发，用户以为成功了） | 1.3.31 的通知判据是 `shouldNotify == (succeeded > 0)` ⇒ **只报喜、失败整轮沉默** ✗；且 `awaitingConfirmation`（待核验）**根本没被带进通知** ⇒ 正文「已续签 1/3」看不出另外 2 个是待核验 ✗；本轮「根本没跑起来」的三档（让位给非续签操作 / 取锁等满 30 秒 / 整轮抛错）**一条都不发** ✗ | **SideStore `BackgroundRefreshAppsOperation.scheduleFinishedRefreshingNotification(for:delay:)`**（`upstream/SideStore/SideStore/Core/Operations/StandaloneOperations/BackgroundRefreshAppsOperation.swift:160-225`，逐行核实）：① 成功且结果**非空** ⇒ `Refreshed Apps` / `All apps have been refreshed.`（`:170-179`）；② **失败也发** ⇒ `Failed to Refresh Apps` / `error.localizedDescription`，`shouldPresentAlert = true`（`:190-195`）✓；③ **例外静默**：`OperationError.noConnection / .noVPN / .noInstalledApps` ⇒ `shouldPresentAlert = false`（`:180-184`）；④ `delay > 0` 时用 `UNTimeIntervalNotificationTrigger`，**App 仍在前台运行就反复重排同 identifier** 把通知往后推（`:204-216`）；⑤ identifier 用每次操作的 `refreshIdentifier`，先 `cancelFinishedRefreshingNotification()` 再 `add`（`:163`、`:247-249`） | **跟「失败也发」这一半，其余按 Seal 结构取舍** ✓（2026-09-28 实施，1.3.32）。<br>① `shouldNotify` 改 `total > 0`（有项要续签就发，**含全失败**）—— 与上游「失败也发」一致 ✓；`total == 0` 不发，与上游 `.noInstalledApps` 静默一致 ✓；<br>② **不跟**「`.noConnection`/`.noVPN` 静默」：Seal 的通道瞬时错误在**轮内就重试**（`DeviceChannelTransientPolicy`，见上行 1.3.29），能走到「整轮抛错」的多半是重试后仍失败 ⇒ 按用户要求**要报**（用户死命令：失败必须让用户知道，不能静默）；<br>③ **不跟**「前台反复重排、不弹」：Seal 这条通知只服务**快捷指令后台触发**那一轮（`openAppWhenRun = false`，用户通常不在 App 内），且用**固定 identifier 覆盖**而非延迟重排（`:147` 注释已写明「不做结果指纹去重」）；<br>④ **Seal 额外补上游没有的三档**：让位给非续签类操作（导入配对文件 / 管理证书）/ 取锁等满 30 秒 / 整轮抛错 —— 上游**没有 `OperationCoordinator` 单飞闸门**，不存在「让位」这一类（`SEAL-BACKGROUND-016`）。<br>守卫 **R106** 扩展（④ 判据改写 ＋ 新增 ⑥；断言 5→6、变异 7→8）。 |
| **2026-09-29** | 🔴 **RemotePairing 端口要不要持久化**（真机：每次进 Seal 续签/安装第一下先撞默认端口 49152 再 Bonjour 重查，进来的卡顿 =「续签慢」） | 1.3.38 之前 `Minimuxer.remotePairingPort`（`private static var`）冷启动恒回 `MuxerConstants.rsdPort`＝49152；`setRemotePairingPort` 只写内存 + 通知 Rust（作废旧端口 RSD 缓存）、**不落盘**；Bonjour 发现只在失败后触发、采纳后也不持久化 ⇒ 设备端口一变，每次冷启动都「撞 49152 → 就绪失败 710 → 重查（浏览 1.8s + 解析 1.2s）→ 换端口」✗ | **SideStore `MinimuxerWrapper`**（`upstream/SideStore/SideStore/Core/DeviceApi/MinimuxerWrapper.swift:14-29、:65`，逐行核实）：冷启动从 `UserDefaults.standard.lastDiscoveredRemotePairingPort` 恢复（`> 0 && <= 65535` 才用，否则回落 `MinimuxerConstants.remotePairingPort`）；`resolveDiscoveredRemotePairingPort` 成功后 `UserDefaults.standard.lastDiscoveredRemotePairingPort = Int(resolved.port)`；另有 `remotePairingPortOverride`（手动覆盖）与 `isAutoRetryRemotePairingPortEnabled`（默认 true）两键 ✓ | **跟** ✓（2026-09-29 实施，1.3.38）—— 按 Seal 结构改造：端口单一事实源本就在 `Minimuxer.swift`（static var，不同于上游放在 wrapper 的 `remotePairingPortCache`），故把持久化**内聚到 `Minimuxer.swift`** 三处 —— ① 冷启动 `restoredRemotePairingPort()` 从 UserDefaults 恢复（非法值回落默认）；② `setRemotePairingPort` 采纳新端口后写回 + `synchronize`（后台进程被回收也不丢）；③ `resetRemotePairingPort` 换设备/重新导入配对时 `removeObject` 清掉（避免残留上一台设备的死端口）。<br>**不跟**上游的 `remotePairingPortOverride`（手动覆盖）与 `isAutoRetryRemotePairingPortEnabled`（开关）两键 —— Seal 端口全自动自愈、不暴露手动覆盖/开关，符合「完全自动化、不增加操作复杂度」的用户约束。守卫 **R109**（1 断言 ＋ 2 变异）。 |

> **⚠️ 分清两种「Seal 多出来的东西」**（用户 2026-09-19 指示「比 SideStore 严格就去除」时）：
>
> | 类型 | 例子 | 处置 |
> |---|---|---|
> | **更严格**（额外的**限制/保守** ✗） | 白撤证书 / 过度节流 | **去掉** ✓ |
> | **更完整**（额外的**健壮性/恢复** ✓） | `withSessionRecovery` / 守卫 | **保留** ✓ |
>
> **上游「没有」不等于「更好」** ✗ —— 今天的 1100 恰恰证明：上游不处理它，Seal 必须自己处理 ✓。

---

## 五、SideStore 流水线的对照入口（27 个操作，按相关度排序）

SideStore 的签名/刷新是一条**显式流水线** ✓（`SideStore/Core/Operations/PipelineOperations/`）：

| 与 Seal 的哪个问题相关 | SideStore 的操作 |
|---|---|
| **证书轮换**（「0 张证书」风险区） | `UpdateAppCertificateOperation` / `VerifyCertificateOperation` / `CacheSigningCertOperation` / `EmbedSigningCertOperation` |
| **扩展的 App ID**（Seal 写死顺序 ✗） | `PrepareAppExtensionBundleIDsOperation` / `RemoveAppExtensionsOperation` |
| **Apple 请求窗口**（anisette 寿命） | `FetchProvisioningProfilesOperation` |
| **安装 / 上传** | `StageAppOperation` / `SendAppOperation` / `InstallAppOperation` / `CleanStagedAppOperation` |
| **自定义名称 / 图标** | `UserCustomizationOperation` / `ChangeAppIconOperation` |
| **前置检查** | `PreflightChecksOperation` |

另外 SideStore 把 anisette 单独做成一个模块 ✓：
`SideStore/Core/Anisette/{AnisetteProvider, OnDeviceAnisetteManager, AnisetteServersManager}.swift`
（Seal 对应 `AnisetteClient` / `AnisetteServerStore` ✓ —— 命名都几乎一样 ✓）

---

## 六、怎么执行（每次改签名/续签链路之前）

1. **查台账**（第四节）：有相关条目 ⇒ 直接用结论 ✓；
2. **没查过** ⇒ 用下面第七节的命令把上游对应文件拉下来读；
3. **读完写台账** ✓（一行：日期 / 对象 / 两边做法 / 跟或不跟 ✓）；
4. **如果「跟」** ⇒ 按 Seal 的结构改造（**不是照抄** —— 语言与结构不同 ✓）；
5. **跑守卫** ✓（守卫是「本仓已踩过的坑」的沉淀 ✓）。

---

## 七、拉取上游文件（`gh` 已登录）

```bash
# AltStore
gh api "repos/altstoreio/AltStore/contents/<路径>" --jq '.content' | base64 -d

# SideStore
gh api "repos/SideStore/SideStore/contents/<路径>" --jq '.content' | base64 -d
```

落盘建议放 `build/upstream/`（`build/` 不进版本库 ✓）。

---

## 八、不要对齐的部分（Seal 独有，别去「跟」）

- 免费账号 **App ID 名额**与主 App/扩展的**准备顺序**策略；
- **设备端描述文件回收**（含「扩展随父保留」的判定）；
- 「**两张表同源**」「**同一规则只落一条链路**」这类本仓历史坑的守卫；
- 自替换 / 续签事务（`SelfReplacementTransaction`）；
- 本地准备的**分段时间日志**（解压 / 改写 / 瘦身 / 归一化 —— 为 CPU 预算服务 ✓）。

---

## 九、🔴 **签名器已换成上游**（2026-09-19，用户死命令）

> 原话：「**一个代码不漏地给我抄 不要打补丁 签名器不一样你就换啊 这个签名不是签不了大包吗**」
> ＋「**禁止乱发明**」＋「**照抄吧**」。
> 方案 **B**：**只抄 SideSign 的签名能力**，不带它的 anisette / 门户 ✓。

### 9.1 换之前 → 换之后

| | 换之前 | 换之后 |
|---|---|---|
| 签名内核 | `Vendor/rork-sign`（`rorkai/rork-sign` 0.6.5 ＋ **4 个文件**的 Seal 补丁 ✗） | **`Vendor/CodeSignKit`**（`mahee96/CodeSignKit`，**原样 vendor** ✓） |
| 重签层 | `Seal/Infrastructure/Signing/RorkAppSigner.swift`（Seal 自写 ✗） | **`Vendor/SideSign`**（`mahee96/SideSign` ✓）＋ 薄适配 `SideSignAppSigner.swift` ✓ |
| 内存策略 | 整块读 ＋ 原地改 ⇒ 峰值 **2.11 GB** ⇒ jetsam 批量杀后台 ✗ | **mmap 读 ＋ `subdata` 复制后改 ⇒ 全程 1 份** ✓（**R57** 钉住 ✓） |
| 签名缓存 | `SigningCacheOptions`（`rork-sign` **独有** ✓） | **没有** ✗ ⇒ 每次**全量重签**（`SigningCacheStats` 恒 `(0,0)` ✓） |
| 逐 bundle 诊断 | `AppSigningOptions.diagnostics` ✓ | **没有** ✗（上游 `verboseLog` 走 `print` ⇒ **进不了导出日志** ✗） |
| FairPlay cryptid 清零 | 有补丁 ✓ | **没有** ✗ ⇒ **可能「装完启动崩」** ✗✗（**最高风险** ✓） |
| 签名身份读取 | `RorkSigner.checkMachOCodeSignatures`（**整块读** ✗） | `CodeSignKit.MachOParser`（**mmap** ✓）—— **R55** 钉住 ✓ |

### 9.2 为什么「整个仓库拿来」

用户指示「**直接整个仓库拿来，不允许你有什么什么太大、什么什么太多的想法**」✓
⇒ 上游仓库已放进 `upstream/`（7 个：`AltSign` / `AltStore` / `AnisetteKit` /
`CodeSignKit` / `SideSign` / `SideStore` / `rork-sign` ✓），
实际参与编译的是 `Vendor/` 下的**副本** ✓（`project.yml` 用 `path:` 引用 ✓）。

### 9.3 `Vendor/SideSign` 的删减（方案 B）

| 删掉 | 为什么 |
|---|---|
| `Sources/Anisette/`、`Sources/DeveloperPortal/` | Seal 用自己的 anisette（`AnisetteClient`）＋ `AltAppleAPI` ✓ |
| `Models/{AnisetteData,Session,AuthSession,AuthDevice,CertificateRequest,CertificateType,DeveloperPortalResponses,AppID,AppGroup,ProfileType}.swift` | 属于上面两层 ✓ |
| `Compatibility.swift`、`Constants.swift` 的 `Anisette` 段 | 同上 ✓ |
| `Logging.swift` 的 `import AnisetteKit` ＋ `AnisetteKitLogging.setLogging` | 同上 ✓（⚠️ 注释里两个标识符曾被 `python -c` 的**反引号**掏空 ✗，2026-09-19 已修 ✓） |
| `CLI/` ＋ `Package.swift` 的 `sidesign` 产品与 `executableTarget` | 整段建立在已删的门户层上 ⇒ **根本编译不过** ✗ |
| `Tests/SideSignTests` 里 2 个用例（CSR / DeveloperPortal） | 同上 ✓（其余 3 个：`Device` 模型 ＋ 两个 `Archive` 往返 ⇒ **保留** ✓） |

### 9.4 `Vendor/CodeSignKit` 的改动

🔴 **2026-09-26 起不再是「只有 `Package.swift`」** —— 本仓在这份上游副本上做了
**6 处性能改动**（首次签名 / 续签提速，1.3.23）。**改动清单与逐处理由见
[`docs/upstream/codesignkit-perf-1.3.23.md`](upstream/codesignkit-perf-1.3.23.md)** ✓，
守卫 **R91** 钉住「不得静默回退」✓。

2026-10-26 再增加：CodeDirectory 页哈希按有限线程并行；CodeResources 结果写入加锁，资源读取失败时停止签名，避免把空数据签进去。背景与边界见上述清单末尾。真机大包复测前不宣称具体提速倍数。

⚠️ **同步上游之前必须先读那份清单**：本仓不能 `git merge` / `git rebase` 上游
（历史被重建过、没有共同祖先）⇒ 只能语义对照 ⇒ 一次「照抄上游」就会把这些优化全部回退 ✗。

`Package.swift` 的改动（早先那一处，仍然有效）：`swift-crypto` 由 `4.3.1` → **`4.5.2`** ✓
—— 不改会与根包冲突，CI 实报「gsacryptokit depends on swift-crypto 4.3.1 and root depends
on 4.5.2」✗。

除上述之外，其余文件**逐字节原样** ✓（2026-09-26 复核：未改动文件
`RequirementsBuilder.swift` / `SuperBlobBuilder.swift` / `Constants.swift` 与上游 `diff -q` 全 SAME ✓）。

### 9.5 🔴 换签名器带来的三个已知风险 → ✅ **真机已验证**（2026-09-20，构建 175）

> 真机日志 `Seal-log(28).txt`，**定版 `构建 1.1.16 (175)`** ✓

1. ✅ **装完能不能启动** —— **两个 App 都能打开**（LiveContainer 4.8 MB ＋ 抖音 657.6 MB）
   ⇒ **FairPlay `cryptid` 这条风险排除** ✓
   （上游 `CodeSignKit/MachOParser.swift:555` 仍只有「读」没有「清零」✓，
     但实测**不影响启动** ✓；若将来出现「装完点开就闪退」，原型补丁见历史提交 `b548021` ✓）；
2. ✅ **大包会不会被 CPU 预算杀掉** —— **没被杀** ✓：抖音（657.6 MB ＋ 9 bundle）全程走完
   —— 本地准备 44 秒（解压 7 ＋ 归一化 37）＋ **重签 78 秒** ＋ 打包 43 秒 ＋ 安装 121.6 秒 ✓
   （对比构建 147：签抖音 90 秒 CPU / 166 秒 ⇒ 撞「180 秒内 50%」上限被系统杀掉 ✗）；
3. 🟡 **日志里还能不能看出「死在哪个 bundle」** —— ⚠️ **仍是已知的能力退化** ✓
   （上游 `verboseLog` 走 `print` ⇒ 进不了 Seal 的导出日志 ✗；本次没崩所以没暴露 ✓）。

**⚠️ 真机暴露的另一处（与签名器无关）**：描述文件回收多轮 `回收中止：阳性对照未通过` ✗
> 🔴 **更正（2026-09-20）**：阳性对照用的是 `Bundle.main.bundleIdentifier`
>（**当前正在运行的 Seal 自己** ✓）⇒ **选得对** ✓；早先写的「挑错了对象」是**错的** ✗。
> **真实规律**：两次中止都在**刚启动**（冷启动后 22 秒 / 自替换重启后 60 秒），
> 同行都带 `dump 尝试 N 次`，16 秒后再跑就正常 ✓
> ⇒ 强烈指向「**启动早期安装通道还没就绪**」✓ —— fail closed **正确** ✓（**保护，不是回归** ✓）。
> ⚠️ 根因未最终确认（`unavailable` 把**超时**与**抛错**折叠成一个值 ✗）
> ⇒ 已补诊断（守卫 **R58**：探测带**耗时** ＋ **再问同一个 ID 一次**）⇒ 下份日志即可定性 ✓。

### 2026-10-15 — GrandSlam 503、2FA 与 SideInstaller 对齐

| 对照项 | 上游结论 | Seal 处置 |
|---|---|---|
| Android Anisette 指纹 | 用户提供且已能登录的 SideInstaller IPA 及其 isideload 源码使用 Pixel 7 / Android 14 / `com.apple.akd/1.0` | **跟**：`AnisetteClient.fetchLocal` 使用相同身份，并和本机 CoreADI 数据同源 |
| GrandSlam 与 2FA 请求契约 | SideInstaller/isideload 使用 `akd/1.0 CFNetwork/808.1.4`；初始与可信设备请求为 XML plist，短信端点为 JSON PUT/POST | **跟**：不再混入 SideSign 的 Xcode/buddyml 或 Apple Music 身份 |
| `Status.hsc = 409` | Apple 已发送可信设备验证码时可能省略 `au`；上游把它视为 `pushedCode` 并直接显示验证码输入 | **跟**：AltSign 识别顶层/Status `au` 和 `hsc=409`，复用 Seal 现有验证码 broker |
| 认证会话与重复提示 | 上游每次 GrandSlam 请求关闭连接；已处理 pushed code 后阻止循环再次提示 | **跟**：短生命周期会话 + `Connection: close`；单次登录上下文记录已处理状态 |
| 503 分类 | 503 是 Apple 登录服务/边缘响应，不是账号状态或 Anisette 服务器事实 | **跟**：`SEAL-NET-503`，只提示稍后重试，不清除现有账号/ADI 标识 |

对照来源：用户提供 `sideinstaller-v1.5.1-d85d59dab8cd.ipa` 的 REA 静态字符串，以及 `nab138/isideload` 当前源码（本地检出 `C:\Users\Administrator\AppData\Local\Temp\isideload-reference-20261015`）；对照 IPA 使用 REA 完整性证据 `ev_f165b8f040e17eae45e6bc955f29b119bc591d84d41114bf3ef3ce31139da671`。

### 2026-10-17 — 签名、覆盖安装与续签闭环复核

对照版本：SideStore `d97ec133719d79916675bdaf722b82a8d091d545`、AltStore `56854e66fef2eac32dad88dcbad1dc131d430e60`、SideInstaller `3ef96cef53f415a908e8dc8ead02bb0bde0f0438`。

| 环节 | Seal 现状 | 上游对照与结论 |
|---|---|---|
| 完整签名前置 | 先校验账号、设备 UDID、安装名额并行预热设备通道；在门户签名准备证书、App ID、描述文件前等待通道就绪；随后签全部目标、逐目标校验并打包。另有孤儿证书自动清理在门户本地准备之前执行。 | SideStore 在操作步骤前确保 minimuxer 就绪；AltStore 通过 AltServer 完成门户/安装环节，不能直接照搬到纯设备端。Seal 保留并行预热，并在任何 Apple 签名资源操作前等待并检查设备通道，设备不可达时提前失败。孤儿证书预清理仍是独立风险项，未混入本次修改。 |
| 覆盖安装与重试 | 签名包独立落盘，保存哈希；安装前验证文件、哈希、有效期、Bundle ID、主包与扩展 profile。安装失败保留原已安装记录和失败签名包，可单独重试安装。 | SideStore 也将 resign、send、install 分为步骤。Seal 的安装前验证与失败产物保留是额外保护，本轮未发现需要照搬上游的缺口。 |
| 只更新描述文件续签 | 以已安装签名者、同一 Team、当前设备和目标 Bundle ID 为依据；不要求本机私钥、旧 profile UUID、旧设备 ID 或完整的旧 target 快照。旧 entitlement 缺失时优先从原始 IPA 重建；Apple 当前不再提供已安装签名证书时自动转完整签名。新 profile 经 Apple 校验、设备注入并逐份读回后才更新本地记录。 | SideStore refresh 按已安装产物的 signer certificate 与 Apple 活动证书核验，不靠 Seal 的 profile UUID / 本机私钥门槛；[Apple profile requirements](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile)列出 App ID、证书和注册设备，[profile regeneration instructions](https://developer.apple.com/help/account/provisioning-profiles/edit-download-or-delete-profiles/)要求失效 profile 重新生成后重新签名。Seal 的 profile-only 是沿用 SideStore 设备注入路径；不能把内部 DB 字段当成 Apple 限制。 |
| Seal 自身覆盖续签 | 通过自替换事务暂存候选包；新进程启动后核验实际安装的 CMS 身份，再结算成功/失败，批量队列等待新进程确认。 | SideStore 有 staged self-reinstall 状态恢复，但判定模型不同。Seal 依赖本项目的自替换路径，不应直接替换成 SideStore 的数据库标记方式。 |
| 扩展共享策略 | 完整签名与 profile-only 续签都从当前可用的 target entitlement 键和值重新计算：兼容扩展共用主 profile，只有超出主 profile 授权的扩展独立；目标数量按 IPA 实际内容处理。旧 profile UUID / 策略标签只作历史记录，不锁住新分配。 | SideStore 的 `useMainProfile` 与 isideload/SideInstaller 的共享实现是整包模式，没有逐扩展混合分配可直接复用。Seal 按目标能力做混合分配；最终以 Apple profile 校验、签名产物校验和设备注入读回为准。源码级单测已补，Swift 云 CI 和真机仍待验证。 |
| SideInstaller 适用范围 | 其 Rust 流程能参考设备端 Apple ID/证书/App ID/profile 与签名操作。 | SideInstaller 不是与 Seal 等价的完整续签/覆盖管理器；其源码说明真实 Apple 登录与账户相关端到端行为未完全验证。只借鉴其已验证的具体请求/签名做法，不把整个工具链视为已验证标准。 |

本轮首次审计未改 Seal 源码；后续已按逐扩展 profile 绑定方案实现，尚未推送 CI。2026-10-17 后续修订已在签名门户准备证书、App ID 和描述文件前等待安装通道就绪；并行预热仍保留，避免把连接等待全部移到串行路径。

### 2026-10-19 — 待提交签名快照持久化

| 环节 | 上游对照 | Seal 处理 |
|---|---|---|
| 安装后的签名元数据 | SideStore 的 `CacheResignedMetadataOperation` 将 profile、Info.plist 与 entitlement 写入应用目录，安装和续签流程均调用该步骤；它没有与 Seal 相同的 Core Data pending → committed 快照事务。 | **不跟**其存储表示：Seal 安装前必须保留候选快照，验证安装后再整体转正。本次 CI 暴露 Core Data 未保存 `pendingSignedSnapshot` 的缺口；将它作为可选二进制字段持久化，并沿用现有事务边界。 |

对照源码：SideStore `d97ec133719d79916675bdaf722b82a8d091d545` 的 `upstream/SideStore/SideStore/Core/Operations/PipelineOperations/CacheResignedMetadataOperation.swift` 与 `OperationStepDefinition.swift`。

### 2026-10-17 — 前置设备检查、App ID 额度取证与设置文案

| 项目 | 上游实际做法 | Seal 修改 |
|---|---|---|
| 签名前设备就绪 | SideStore `PipelineRunner` 在执行操作步骤前调用 `ensureMinimuxerReady()`；AltStore 通过 AltServer 处理门户/设备流程，不能直接复制为设备端门禁；SideInstaller 的 Rust sideload 流程将 Apple 门户签名与设备安装分开。 | 保留通道并行预热，但签名在进入证书、App ID、描述文件操作前等待同一预热结果并执行通道就绪判定。设备不通时提前失败，不会继续申请 Apple 签名资源。 |
| App ID 名额 | AltSign 的 `ALTAppIDInventory` 保留 Apple 同次列表响应的 `maxQuantity` 与 `availableQuantity`，且允许字段缺失或负值；AltStore 文案也把免费账号限制描述为 7 天注册窗口。SideInstaller 的 `addAppId` 以 Apple 门户返回作为最终结果。 | 将 Apple 返回额度与可见/有效 App ID 数量分开存储和显示；仅在 Apple 明确返回非负可用额度且不足时预拦截。注册被拒后绕缓存强制重读并记录 Apple 返回值，用于查明“列表只有 8 个但拒绝新建”，不再把列表数推算成剩余额度。 |
| 支持、协议、关于 | Apple 隐私要求关注实际数据流及第三方 SDK/服务的数据处理；SideStore/AltStore/SideInstaller 没有可复用的 Seal 文案或页面。 | 协议卡片改为不透明内容表面；补齐 MJorb 个人开发者身份、Apple/Anisette/更新服务数据流、钥匙串卸载边界和准确的支持文案；实质更新协议版本并触发重新同意。 |

上游依据：`upstream/SideStore/SideStore/Core/Operations/PipelineRunner.swift`、`upstream/AltSign/Sources/Model/ALTAppIDInventory.swift`、`upstream/AltSign/Sources/ALTAppleAPI+Operations.swift`、`upstream/AltStore/AltStore/Operations/Errors/OperationError.swift`，以及 SideInstaller/isideload `dev/app_ids.rs` 与 `sideload/sideloader.rs`。此处只移植可对应的机制，不把其他项目的产品文案当作 Seal 事实。

### 2026-10-15 — SideInstaller RemoteV3 作为唯一 Apple 门户会话

| 对照项 | SideInstaller / isideload | Seal 处置 |
|---|---|---|
| Anisette 默认来源 | 上游源码 `RemoteV3AnisetteProvider::default()` 默认 `https://ani.jkcoxson.com`；但**用户提供的 sideinstaller-v1.5.1 二进制**中 `DEFAULT_ANISETTE_V3_URL = "https://ani.stikstore.app"` | **跟二进制**：默认服务器置首位改为 `ani.stikstore.app`（返回 macOS/Xcode 身份，与 `X-Apple-App-Info: com.apple.gs.xcode.auth` 自洽）；`ani.jkcoxson.com`（Windows/iTunes 身份）降为末尾兜底 |
| GrandSlam 请求指纹 | `base_headers` 在**每个** `GsService2` 请求（`init` / `complete` / `apptokens` / 2FA）上发送 `X-Xcode-Version: 14.2 (14C18)` 与 `X-Apple-App-Info: com.apple.gs.xcode.auth` | **补齐**：此前这两项只出现在 2FA 请求上，SRP `init` / `complete` 缺失 ⇒ Apple 在密码校验前即回 HTML 503（1.2.7 (16) 真机日志）；现已在 `sendAuthenticationRequest` 补全 |
| 会话连续性 | 登录与后续请求由同一 RemoteV3 provider 的持久状态生成 | **跟**：远程 provisioning 独立保存；认证、验证码、团队验证、签名均取同一远程状态 |
| 本机 ADI | 不参与该参考实现的默认认证路径 | **不删除**：旧本机 ADI 与稳定 identifier 仍保存，避免升级时破坏既有本地数据 |

### 2026-10-19 LiveContainer 扩展共享复核

- 官方源码：主应用 https://github.com/LiveContainer/LiveContainer/blob/main/entitlements.xml ，LiveProcess https://github.com/LiveContainer/LiveContainer/blob/main/LiveProcess/LiveProcess.entitlements ，LaunchAppExtension 与 ShareExtension 目录中的同名 entitlements。
- 当前主应用已声明 LiveProcess 的内存、HealthKit 和 App Groups 权限；另外两个扩展声明相同 App Groups。不能沿用旧版本中 LiveProcess 比主应用多权限的结论，固定按应用名称全部独立。
- Seal 改为所有应用均按每个目标可读取到的权限键、值和 App Groups 检测；完整签名与 profile-only 续签都重算共享/独立分配，旧 UUID 与策略标签不再锁住拓扑。缺少旧权限快照时从原始 IPA 重建；最终以 Apple 返回的 profile、签名产物校验和设备读回为准。

### 2026-10-19 AltSign 权限键并发契约

- 本地真实定义 upstream/AltSign/Sources/ALTCapabilities.swift：ALTEntitlement 为仅含不可变 String 的值类型；ALTApplication.readEntitlements 已返回 [ALTEntitlement: any Sendable]。
- CI #48 证实权限字典在异步恢复闭包中传递时键缺少 Sendable；补编译器检查的 Sendable 遵循，保持权限内容和所有认证请求不变。

### 2026-10-19 Seal 实时身份缺失时的记录回退

| 对照项 | SideStore 实际做法 | Seal 处置 |
|---|---|---|
| profile-only 记录回退 | `VerifyCertificateOperation(willResign: false)` 从设备已安装应用读取签名证书，再与 Apple 门户活动证书核对；`CacheSigningCertOperation` 也以 `installedApp` 为身份来源。 | Seal 优先核对运行包 CMS 身份；实时身份缺失或不匹配时，只有持久签名身份、完整目标快照和已签名产物都齐全，才允许走记录通道。Seal 的部分自管理记录回落完整重签。 |

对照源码：`upstream/SideStore/SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift` 与 `CacheSigningCertOperation.swift`。沿用“按已安装签名者核对”的边界；不把 SideStore 的 Core Data 表示直接搬入 Seal。

### 2026-10-19 Seal 首次本机私钥接管

| 对照项 | SideStore 实际做法 | Seal 处置 |
|---|---|---|
| 无本机私钥时的续签 | `VerifyCertificateOperation(willResign: false)` 核对当前安装包签名者；只要证书仍有效就可以只更新描述文件，不要求设备保存私钥。 | **普通 App 与已完成接管的 Seal 跟随**：继续允许 profile-only。首次电脑签名安装的 Seal 若当前运行签名者没有匹配的本机 P12，则由 `SigningCoordinator` 强制完整重签一次以生成本机签名材料；新包确认安装且运行身份匹配 P12 后，后续回到 profile-only。只在协调层加 Seal 专属的一次性接管，不改变通用准入策略。 |

对照源码：`upstream/SideStore/SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift`。

### 2026-10-21 Apple ID 会话保留与失效状态判定

| 对照项 | SideStore 实际做法 | Seal 处置 |
|---|---|---|
| 已保存会话 | SideStore `AuthManager.getAuthenticatedSession()` 通过 `TaskChainCoalescer` 合并并发会话读取，缺少本地 token 才返回未登录；登录后同时保存 Apple ID、密码与 token。 | Seal 保留账号、密码、token 和证书私钥于独立 Keychain 条目；会话过期时先重试只读 Team 查询，再用已保存密码恢复同一账号与 Team。Apple 要求 2FA 时仍交给用户完成。 |
| 错误到账号状态 | SideStore 将认证登录过程与后续签名错误分开处理；设备环境错误不是密码被拒绝的证据。 | 不以 `SEAL-AUTH-102` 前缀整体推断密码错误。只有明确的凭据拒绝代码写入 `needsVerification`；证书请求暂拒与登录握手失败不改变账号状态。 |

对照源码：`upstream/SideStore/SideStore/Core/Auth/AuthManager.swift` 的 `getAuthenticatedSession()`、`upstream/SideStore/SideStore/Core/Operations/StandaloneOperations/SignInOperation.swift` 的凭据保存路径。这里沿用会话与登录态分离的边界；Seal 的自动会话恢复仍通过现有 Apple Portal 服务执行，不绕过 Apple 2FA。

### 2026-10-20 Seal 自替换后的续签状态

| 对照项 | SideStore 实际做法 | Seal 处置 |
|---|---|---|
| profile-only 准入状态 | `VerifyCertificateOperation(willResign: false)` 以设备上实际安装包的签名身份验证续签对象；数据库里的签名中间态不能覆盖“当前运行包已安装”这一事实。 | **跟其事实来源，不照搬存储模型**：`SelfAppRegistrar` 只有在启动时读到当前运行 Seal，或自替换后确认新运行身份时，才将 `AppRecord.state` 写为 `.installed`。续签仍执行原有实时签名者、Team、扩展、版本和待更新源判定；不因状态修复放宽身份准入。 |
| profile-only 结果提交 | `RefreshAppOperation` 将新 profiles 注入设备，并在 `updateInstalledApp` 中更新已安装记录的 profile 后返回原 App。 | **跟随设备端已确认事实**：Seal 逐份读回确认后提交新快照，并保持 `AppRecord.state` 与 `signedArtifactStatus` 为 `.installed`；不等待一个不会发生的重装进程来结算。 |

对照源码：`upstream/SideStore/SideStore/Core/Operations/PipelineOperations/VerifyCertificateOperation.swift`。

### 2026-10-21 profile-only 续签的设备会话占用

| 对照项 | SideStore 实际做法 | Seal 处置 |
|---|---|---|
| 描述文件续签前置查询 | SideStore `RefreshAppOperation` 直接取新 profile 并注入；不会先 dump 设备旧 profile 清单作为准入条件。 | **跟**：移除只写诊断的旧 profile 前置枚举；保留注入后逐份精确读回，作为设备端成功边界。同步修正超时后的排队语义：底层原生调用未返回时不并发发起第二次设备调用，也不让后继事务无限占有前台租约。 |

对照源码：`upstream/SideStore/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift`。

### 2026-10-22 设备事务与扫描冷却交接

| 对照项 | SideStore 实际做法 | Seal 处置 |
|---|---|---|
| 前台描述文件请求遇到设备清单扫描 | SideStore profile-only 刷新直接注入新 profile，没有 Seal 的本机清单扫描与共享探测冷却闸门。 | **不照搬它的无扫描结构**：Seal 保留设备原生调用单飞。前台续签/签名在共享闸门冷却时排队，等待期间阻止新的低优先级扫描与后台保活探测抢占；设备租约冲突也使用有界等待。底层 FFI 未真正结束前仍不重置连接、不并发调用。 |

对照源码：`upstream/SideStore/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift`；Seal 的差异是本机 LaunchServices / misagent 扫描需要与 profile 注入共用设备会话。

### 2026-10-20 App Store 瘦身设备白名单

| 对照项 | SideStore 实际做法 | Seal 处置 |
|---|---|---|
| 同设备系列 IPA 安装 | SideStore 的重签路径没有按 `UISupportedDevices` 建立应用层设备型号拒绝规则；该键只会随输入 Info.plist 进入产物。 | 跟随“不加 Seal 设备型号拦截”的边界：完整签名前从主 App 和扩展 Info.plist 移除 App Store 瘦身白名单；保留 `UIDeviceFamily`、最低系统版本、架构和 entitlements，由 iOS 检查真实兼容性。 |

对照源码：`upstream/SideStore/SideStore/Core/Operations/PipelineOperations/RefreshAppOperation.swift`。这里采取的是移除仅由 App Store thinning 生成的型号白名单，不仿造或修改系统安装服务的兼容性判定。

### 2026-10-21 — 设备清单恢复重试与设备会话租约

| 对照项 | SideStore 实际做法 | Seal 处置 |
|---|---|---|
| 托管 App 状态恢复 | SideStore 将已安装托管 App 及图标缓存到本地，并在设备操作流程中更新状态；它没有 Seal 这种“启动时 VPN 未就绪、之后从本机 / profile / installation proxy 恢复”的链路。 | 跟随其按已安装应用身份更新列表的做法；Seal 从 LaunchServices 与 InstallationProxy 合并应用资料，profile 只补充签名身份。本机清单、InstallationProxy 与 misagent 各走自己的调用路径，可并行读取；每个原生服务只串行自己的不可取消调用。清单完整且设备写入空闲后才结算卸载状态，扫描失败不伪装为空清单，也不挡住签名或续签。 |

对照源码：SideStore `d97ec133719d79916675bdaf722b82a8d091d545` 的 `SideStore/Core/Operations/` 与本仓 `AppRecordRecovery`、`OperationCoordinator`。本机 LaunchServices 可独立恢复名称、版本和图标；签名管理身份结合 profile、LaunchServices Team、Seal 安装标记、安装代理状态等现有信号识别。profile 或配对通道暂不可用时仍显示本机能确认的应用资料，不将未知状态伪造成卸载或空清单。

### 2026-10-22 — 批量续签按 App 并行

| 对照项 | SideStore 实际做法 | Seal 处置 |
|---|---|---|
| 多 App 续签与单项操作 | `PipelineRunner` 用 `withThrowingTaskGroup` 并行执行各 App 的操作管线；后台批量刷新由 `AppManager.refresh(apps)` 统一提交，不以一把批次锁冻结其他页面操作。 | **跟**：批量和单项操作可并行；Seal 现有 `OperationCoordinator` 只协调同一 App 的签名、安装和续签。不同 App 不因另一个续签批次而被入口拒绝；共享的设备原生服务仍由其单飞路径处理。 |

对照源码：`upstream/SideStore/SideStore/Core/Operations/PipelineRunner.swift` 与 `StandaloneOperations/BackgroundRefreshAppsOperation.swift`。
# 2026-10-28 ZIP64 空目录与空 Watch 文件夹

ZIPFoundation 0.9.20 将 ZIP64 扩展中有效的零长度当作缺失，又优先按 Unix 普通文件模式判断目录；某些打包器会对以斜杠结尾的空目录同时使用 ZIP64 零长度和普通文件模式。Seal 按上游库本身的 ZIP64、CRC 流式处理方式做最小修订：仅在标准 32 位字段为哨兵值时读取 ZIP64 值，允许真实零值；仅对内容长度为零的斜杠结尾普通文件条目识别为空目录。非空条目和真正的 CRC 错误继续保留。主项目与 Minimuxer 均指向同一份本地 0.9.20 源码，避免两份解压库行为不一致。空 Watch/AppClips 文件夹不再作为目标拦截；真实 Watch bundle 不改动且仍阻止未经完整支持的签名。
# 2026-10-29 续签前 Apple 会话核验

对照 SideStore `AuthManager.getAuthenticatedSession()` 每次取新的 Anisette 数据并建立 API 会话；Seal 的 Team 核验旧实现虽首次取新头，却在 1100 后复用同一会话进行五次退避，真机耗时约 74 秒后仍需自动重新登录。对齐上游的新鲜请求头做法：只读 Team 核验短暂复查时重新取头；失效仍在时沿用 Seal 既有的本机凭据恢复、原账号与 Team 核对。其余门户读写重试和证书安全边界不改。

# 2026-11-08 签名后动态库加载路径与插件清单

| 对照项 | 当前签名引擎实际做法 | Seal 处置 |
|---|---|---|
| 嵌入式动态库签名顺序 | 本仓调用的 `Vendor/CodeSignKit/Sources/CodeSigner.swift` 先收集嵌入的 frameworks / dylibs，再逐项签名，之后签扩展，最后签主 App；`SignatureVerifier` 可校验 Mach-O CodeDirectory 页面摘要。 | 跟随：最终 IPA 中的插件动态库必须存在、被主程序引用，且代码签名核验通过；否则停止安装，不能拿源 IPA 清单伪装成签后清单。 |
| 根目录 dylib 归一化 | 移动动态库后必须维持 Mach-O load command 指向新位置，并提供对应 `LC_RPATH`。 | 修复命令重写顺序：先写回路径，再重新解析最新 load commands 后追加 `LC_RPATH`；不能用旧命令表重建，否则会覆盖回旧路径。已安装插件清单只从确切签名包恢复。 |

边界：静态核验只证明 dylib 在最终包中、存在主程序加载引用且代码签名有效；不证明运行时已加载，也不使依赖 ElleKit、Substrate 或越狱系统路径的 tweak 在普通 iOS 上生效。
# 2026-11-11 支持所有 Seal 可见设备隧道 IP

用户明确要求：Seal 不按 VPN 应用名称限制设备隧道；只要 iOS 系统把该隧道的设备 IP 暴露给 Seal，就应让签名和续签使用。取消操作没有产生失败日志，因此本项根因来自源码调用链审查，不把“取消”伪记为签名失败。

LocalDevVPN 上游 `TunnelProv/PacketTunnelProvider.swift` 从 provider 配置读取本机地址与 peer，为 peer 添加 /32 路由，并在 packet loop 中交换 IPv4 源/目的地址；它提供的是“设备回环 IP”能力，VPN 名称本身不是协议。Seal 原选路对非 10.7 utun 把本机接口 IP 排在 `ifa_dstaddr` peer 前，且将 TCP 可达作为候选筛选条件；这会先选中隧道本机地址，而不是 app 实际提供的设备端 IP，后续 RSD/lockdown 配对握手便可能不继续。Seal 之前的说明也错误地把小火箭、Loon、Surge 等一概标成可用，源码实际上无法读取其他 App 沙盒中的私有配置。

按“系统暴露什么 IP 就尝试什么 IP”修复：不按 App 名称或私有网段建白名单；从全部活动 utun 收集明确 peer、本机隧道 IP，并保留已知 10.7 设备回环 IP 与少量网段候选；peer 优先。所有候选只探测配对实际使用的端口（RSD 动态端口或 Lockdown 62078），随后仍由 Minimuxer 完成配对握手、读取 UDID 和配对身份核验，不能仅凭 TCP 判定成功。日志现在记录活动接口、peer 和全部候选 IP。其他 App 若将设备 IP 保存在自己的沙盒且未通过系统隧道接口暴露，Seal 无法跨沙盒读取其配置；这不构成 VPN 品牌限制。

SideStore / Minimuxer 的路由入口是设备地址与 RemotePairing 主机的实际连接，并不按 VPN App 品牌筛选。这里沿用设备服务握手作为最终验证，不引入品牌白名单。代码参考：[LocalDevVPN PacketTunnelProvider.swift](https://github.com/jkcoxson/LocalDevVPN/blob/main/TunnelProv/PacketTunnelProvider.swift)。未在非 LocalDevVPN 隧道上实机回归。

2026-11-12 补充（1.0.3 → 1.0.3.129 回归修复）：1.0.3 把设备地址硬编码为 `10.7.0.1`，任何提供 10.7 回环隧道的 App（LocalDevVPN、小火箭等）都能用；无 WiFi 改动改成动态收集后，`10.7.0.1` 被排到「接口本机 IP」之后，代理 TUN 的 fake-ip `198.18.0.1` 抢在前面被选中导致握手 ConnectionReset。修复两点：① 候选排除 `198.18.0.0/15`（IANA 保留段，也是 Clash/小火箭/sing-box/Surge 默认 fake-ip 网段）；② `10.7.0.1` 优先级提前到本机 IP 之前，恢复 10.7 回环优先，同时仍支持真实 ptp 对端隧道。这不构成 VPN 品牌白名单。

# 2026-11-11 VPN 切换后旧通道缓存仍显示就绪


### 2026-12-02 — 导入证书的 OTA 安装与签名导出

- SideStore 的 `InstallAppOperation` 在设备安装完成后才写入已安装记录。Seal 的 OTA 交接由系统负责，沿用这一确认原则，等待窗口结束后继续保留事务供本机清单核对。
- SideStore 的设备暂存和安装步骤适用于其 Apple ID 链路。Seal 的导入证书保留独立的本机 OTA 路径，安装资格在选择整套描述文件时处理，独立导出无需设备通道。

### 2026-12-02 — 单描述文件签名

- LCSign 1.4（9）的 `ZBundle::SignAssetForBundleId` 在候选只有一份时直接返回该份；多候选才进入按目标 ID 匹配分支。Seal 的导入证书路径采用相同的候选分配规则，继续使用现有签名器及系统安装验证。

### 2026-12-02 — LCSign 工作区和大包签名对照

- LCSign 1.4（9）有直接处理 IPA 和先解包入工作区两条入口。目录签名的 Mach-O 用文件映射读取，归档流式路径仍可传入内存 Mach-O。Seal 保留 SideSign 与 CodeSignKit，用分块方式处理大二进制，并在分享编辑和签名间复用隔离的原包解压结果。
- OTA 仍复用现有本机服务与安装确认事务。传输进行时按活动续租等待，并通过同一产物的哈希避免重复交接。

### 2026-12-02 — 嵌套组件可执行文件去重

- SideStore 的重签操作把组件签名交给底层签名器。Seal 使用的 CodeSignKit 递归搜集组件目录和独立 Mach-O，原实现会登记同一框架的目录和可执行文件。保留现有签名顺序，由组件目录签署自己的可执行文件，独立 Mach-O 列表只保留其余文件。

### 2026-12-02 — 共享描述文件的内存权限

- SideStore 的 `ResignAppOperation` 使用门户已分配的描述文件准备和签署组件。Seal 在分配描述文件前使用现有扩展能力比较，自动申请唯一缺失的 `increased-memory-limit`，随后由现有 Apple 能力接口与签名器核验授权。

### 2026-12-02 — LCSign 插件的宿主和产物对照

- LCSign 1.4（构建 9）以内部动态库为单位识别 DEB 目标。Seal 复用现有插件编辑与签名器，为每个库解析主程序、扩展和 Framework，并在分享和签名中核验目标及组件。
- Seal 的附件沿用可复用的原包缓存与应用级编辑计划。临时工作副本按实际宿主同步引用与资源。保留 iOS 加密状态和 Mach-O 绑定检查。

### 2026-12-02 — 动态库依赖解析和移除

- [Apple dyld](https://github.com/apple-oss-distributions/dyld/blob/main/common/MachOFile.cpp) 的加载命令扫描接受 4 字节对齐。Seal 读取旧插件时沿用这一判断，新命令仍按 8 字节写入。
- 依赖解析用 SDK 的 dyld 共享缓存查询识别没有独立磁盘文件的系统库。外部插件移除核对实际绑定和重导出编号，避免因其他签名器排列签名命令的方式不同而误拦。
- LCSign 1.4（9）带有包含 ElleKit 模块的 arm64/arm64e LoadControl 引擎和单独的 arm64 Substrate 库，内部有 `arm64e LIB64` 兼容分支。Seal 先沿用已有工作区，在同批附件及包内按架构和实际 `LC_ID_DYLIB` 找兼容依赖；内置运行库和该 ABI 修补未纳入本次实现。

### 2026-12-02 — 随 Seal 提供 ElleKit 运行库

- 构建自 [ElleKit 1017a0d](https://github.com/tealbathingsuit/ellekit/tree/1017a0d09606ea49ba8bc4d6cccc530d372e640e) 的独立 iOS 动态库目标，使用 BSD-3-Clause。Xcode 26.2 SDK，部署目标 17.4，Release 构建使用 arm64 与 arm64e，安装名为 `@rpath/libellekit.dylib`。
- 复建命令为 `xcodebuild -project ellekit.xcodeproj -scheme ellekit -sdk iphoneos -destination generic/platform=iOS -configuration Release -derivedDataPath <build-dir> ARCHS='arm64 arm64e' ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO IPHONEOS_DEPLOYMENT_TARGET=17.4 LD_DYLIB_INSTALL_NAME=@rpath/libellekit.dylib`。将产物 `libellekit.dylib` 与上游 `LICENSE`（归档名 `ElleKit-LICENSE.txt`）放入 `Seal/Resources/SealElleKit.sealruntime` 的 ZIP 根目录。
- 上游通过别名提供 Substrate、libhooker 和 CydiaSubstrate 接口。Seal 共用一份库，先寻找外部兼容提供者，缺少所需强依赖时才部署，将许可证一起复制到目标 IPA，跟随原有签名及产物核验。

### 2026-12-03 暂存重试与安装回执

- 沿用 SideStore 的 AFC 暂存和 installation proxy 顺序，继续在同一缓存 RemotePairing 会话上传与安装。Seal 暂存换名后将校验通过的实际文件名直接传给安装代理。
- Seal 的签名产物标记与安装恢复事务用于确认连接中断后的结果。仅在确认新产物已安装时更新记录，应用数据容器留给系统原地覆盖。

- 对照 libimobiledevice 安装代理，优先读取设备的错误名称，附带描述和编号。普通应用重签与已签 IPA 安装沿用原恢复记录，续签队列按本次安装编号结算。

- 安装回执不明确时沿用 Seal 的安装恢复记录。核验当前设备与候选包后重发已签 IPA，避免重新分配 App ID 或签名材料。仍在系统处理窗口内的提交、系统已拒绝或用户取消的操作不自动重发。

- 只在可恢复错误上延长同一轮等待，单次连接与安装调用继续走已有时间预算。系统原生安装尚未返回时等待其结果，已确认未落地时才重用同一签名产物补传。

- 蜂窝换网后按原通道恢复连接，安装仍使用当轮已签名产物。付费证书的本地 OTA 先复查临时失败的清单，系统接收安装链接后等待登记结果，登记前不提交成功状态。
