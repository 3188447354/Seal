# 2026-12-18｜Box 侧边 Dock 切客（1.1.20）

需求：MJ 定版侧边拉出 + Mac Dock 复刻 + 液态玻璃 + 丝滑，交互动效全部到位，不许静态摆样子；基于远程 develop/box-runtime 最新头 a500816（1.1.19）实现，工作树文件与该头一致（本地 HEAD 为旧基线、改动未提交，推送按文件清单）。
实现：新增 BoxSideDock.swift（UIKit 自绘，CADisplayLink 120Hz 积分）：左边缘把手+边缘手势拉出，揭示进度手指 1:1 驱动、过开橡皮筋；上下搓按高斯波浪曲线放大（中心 +62%、邻居递减、连续插值），布局每帧按放大尺寸重排、邻居被推开、Dock 高度随之生长、图标向外 bulge；放大客名称浮现于 Dock 右侧；每跨一个客 selection 轻震，打开/激活 impact，取消 light；松手切换、搓到小房子回 Seal、拉回边缘取消、点选可用、点空白收起；收起/打开弹簧积分带过冲。液态玻璃 iOS 26 用 UIGlassEffect interactive，低版本 ultra-thin blur+发丝边。管理器供运行中客真实图标/名称（导入库缓存、5 秒节流刷新）、启动序排列；切客用出客快照盖窗、dismiss/present 无动画、快照 0.28 秒淡出放大，Seal 界面不闪；看门狗与回家路径都淡掉快照防悬空。宿主 overlay 小房子移除，改为 hostOverlayView 通用宿主层（Dock），经典模式客内按钮保留。
验证：本地静态自检（括号平衡、API 可见性、私有 API 零新增、Swift 6 并发无新构造），无编译器、守卫不本地执行；error-code inventory 未 regen（管理器行号漂移，推送前须 regen 并同推）。待 CI compile-gate 与真机验拉出跟手、搓动放大、松手切客不闪、回 Seal、取消。

# 2026-12-18｜1.1.18 关闭客再打开 SEAL-BOX-515 + 双小房子（1.1.19）

现象：MJ 真机客能进、能切、小房子能返回；关闭客再打开报 SEAL-BOX-515「容器目录无效或包含不安全的符号链接」，全部关闭重开才行；回到 Box 页小房子两个，小的好用、大的点击没反应。
根因：① LCBootstrap 把容器 tmp 链接到客进程 TMPDIR（多任务为扩展容器），BoxBootstrap.checkedDirectory 只放行指向宿主 temporaryDirectory 的 tmp 链接，两者永不相等，跑过一次的客重开必 515；另一客 reuse 路径未走 initialize 故可重开。② 宿主 overlay 小房子（48pt，BoxGuestSceneViewController）与客内 BoxHomeButton（56pt）同时安装，客内按钮的返回通道被沙盒丢弃，点击无反应。
修复：① tmp 链接自愈——宿主启动前删旧链接重建真实目录并写 box.log，客 bootstrap 启动时重链自身 TMPDIR；校验失败日志写目录名与形态。② BoxHomeButtonInit 在 liveprocess 模式不安装，经典模式保留（无宿主 overlay）。
验证：本地静态自检+打包前硬检查清单，无编译器、守卫不本地执行，待 CI 与真机验单客关闭再打开、只剩一个小房子。

# 2026-12-18｜1.1.17 真机仍 SEAL-SIGN-403 Payload/.（1.1.18）

现象：MJ 真机日志 prepare guest failed stage=unpack error=无法签名：IPA 路径超出解压目录：Payload/。(SEAL-SIGN-403)，两客全灭，含 1.1.16+ 新日志行。
根因：拒绝点全仓只有 SigningWorkspace.extractSigningArchive 的 targetURL.path.hasPrefix(rootPrefix) 一处。1.1.17 规范化后 path=Payload 本应通过；不对称在 standardizedFileURL——已存在的解压根（共享容器 /private/var 与 /var 形态）标准化时解析符号链接，尚不存在的子路径不解析，前缀比对失败，首条目必拒。1.1.15 截图同错、1.1.17 规范化未触及此点，故三版同灭；新增单测在 CI swift-regression 既有红里未被单独核对。
修复：目标路径从标准化根目录词法派生（path 已规范化、无点/越界/绝对，词法派生不可能逃逸），不再单独标准化子路径；客符号链接目标改词法组件解析判逃逸；BoxContainerStore 备份导入同形态一并改。错误原因补规范化路径便于归因。单测新增符号链接父目录 + Payload/. 首条目走 unpackGuestWorkspace 全链。
验证：本地静态自检+打包前硬检查清单，无编译器、守卫不本地执行，待 CI 与真机验三客启动。

# 2026-12-17｜1.1.15 真机弹窗 SEAL-SIGN-403：Payload/. 点条目误拒（1.1.17）

现象：MJ 截图弹窗「无法签名：IPA 路径超出解压目录：Payload/。(SEAL-SIGN-403)」，三客启动全灭。
根因：ArchivePathValidator.isSafe 对任何 `.` 组件一律判不安全，normalizedArchiveEntryPath 也不去掉点组件；第三方打包器常见的 `Payload/.`、`./Payload/`、`Payload//X.app/`、尾斜杠目录条目全被误拒，与 1.1.16 修的符号链接是两回事。
修复：ArchivePathValidator 新增 normalizedArchivePath——拒绝绝对路径/`..`/反斜杠/控制字符/盘符，去掉空组件与 `.` 组件，根点条目（`.`/`./`）归一为空串由调用方跳过（解包时消费 CRC 后跳过）；isSafe 改为「可规范化且非空」，`.` 单独仍不是合法文件名。接入面：SigningWorkspace validate/extract、IPAArchivePathPolicy（isMainInfoPlist/isPackagingMetadata/canImportDownloadedIPA/编码选择）、IPAParserService archivePath、AppSources 插件扫描、DebPluginPackage、BoxContainerStore 备份导入。单测：ArchivePathValidatorTests 覆盖 Payload/.、./Payload/、Payload//Demo.app/、内层 ./ 与越界/绝对/盘符拒绝；SigningWorkspaceTests 新增 unpackGuestWorkspace 点条目解包与越界拒绝集成测。
验证：本地静态自检+打包前硬检查清单，无编译器、守卫不本地执行，待 CI 与真机验三客启动。

# 2026-12-17｜1.1.15 客启动全灭「无法签名」（1.1.16）

现象：组解析成功，导入 3 客 ok，prepare guest 后 1 秒内 launch failed: 无法签名，三客全灭。
根因：日志只有标题是 ImportFailure.localizedDescription 只回 title，reason/code 被吞，无法归因（日志缺陷本身）。准备链上 1 秒内全灭的确定性拦截只有解包校验两处：① validate/extract 对符号链接条目一律 SEAL-SIGN-403 拒绝——客包框架 Versions/Current 等链接极常见，签名打包拒绝合理（要重打包），客原地加载不该拒；② 空间门槛套签名公式 expanded+ipa+300MB，客不产出输出包，峰值只有解压树，近满设备误拒。
修复：unpackGuestWorkspace 放行安全符号链接（相对、≤4KB、解析后仍在工作区内才原样重建，越界仍 403）；客空间门槛改 expanded+100MB；BoxRuntime 失败日志/界面写 title+reason+code，prepare 补 unpack/sign 阶段日志与底层错误原文。签名链其余调用点保持原拒绝行为（默认参数 false）。
验证：本地静态自检+打包前硬检查清单（API 可见性/并发/守卫字符串/错误码登记），无编译器、守卫不本地执行，待 CI 与真机验三客启动。

# 2026-12-17｜1.1.15 CI 编译红：Swift 调私有 NSExtension 方法

现象：compile-gate 红，BoxMultitaskManager.swift:443 `NSExtension has no member 'beginExtensionRequest'`、:448 `cancelExtensionRequest`。
根因：逃逸 staging 的扩展探针 spawn 写在 Swift 侧，但 begin/cancel 是私有 API，只在 FoundationPrivate.h（ObjC）声明，Swift 看不见；且 begin 本身返回 void、request ID 经 completion 回传，Swift 侧误当同步返回。正常客启动走 BoxGuestSceneViewController.m 的 ObjC 调用一直没事，只有新探针踩中。
修复：探针下沉 ObjC——BoxGuestSceneViewController 新增类方法 probeExtensionContainerWithIdentifier:completion:（lookup→空请求 begin→3 秒后 cancel→0.5 秒后 completion，lookup 失败回 NO 并写 box.log）；Swift probeExtensionContainer 改 withCheckedContinuation 调它。全仓扫 Swift 侧 begin/cancel/pidForRequestIdentifier/setRequest*Block/preferredLanguages/extensionWithIdentifier/NSExtension( 同类误用，清零。版本不升（1.1.15 未交付）。
验证：本地静态自检（无编译器、守卫不本地执行），待 CI compile-gate 过。

# 2026-12-17｜Box+hotd0g 全链审计一次修完（1.1.15）

现象：MJ 下令一次解决所有问题，验收原话「正常打开客运行，正常返回 Seal，全程不需要退出 Seal」，经典回退不算通过。另发第三方插件 -1.3.7.dylib 供对照。
根因/审计：四路并行全链审计（存储启动返回/导入签名钥匙串日志/hotd0g/LC 对照）+ 插件逆向。插件是寄生 LC 宿主的悬浮菜单，无组探测/spawn/dlopen/书签，保证来自 LC 宿主签名，Seal 无可照抄容器层；借鉴其纪律（启动前身份复核、容器占用、选单只清自己写的值、私有类多级回退、全局单飞）。
修复：组解析 Swift 补授权组第一候选与 ObjC 对齐、后缀收紧；签名侧证书路组须 profile 授权才声明、免费路记录组同步扩展；宿主-扩展组不一致或组不可用走 hotd0g 逃逸 staging（客拷入扩展自有容器 mmap、数据日志软链、iCloud carrier 自动 bootstrap 不选文件夹、探针 spawn），失败分类落 box.log+Box 页横幅，经典仅最后落点；宿主 overlay 小房子为返回保证路，客内三路辅助，flag 轮询扫全部 running；三书签窄化；ready 门 45 秒总期限、标记移至客 main 前、生存窗；切客看门狗+generation；经典占用拒双开；deleteApp/importIPA 运行守卫下沉必填、purge 移到提交后；box.log 单 fd flock 原地轮转防并发丢行/截断；导入预检 2GB 上限。hotd0g：微信快照损坏自愈、关闭还原失败重锁、容器变化重定位；QQ 偏好解析失败中止不清空、容器归属核对、偏好目录补建；载体失败可重试、退避不挡主动开关；QQ 号日志打码+正则兜底；错误文案 001/002/003/005/008 修正、分类只看首行、关闭不受版本门槛、App Store 版实际版本查询、成功反馈。carrier 选文件夹确认卡点：核心不接受用户书签、无接线入口，改 iCloud 引导文案。硬卡点：重装换签名后旧组容器无 entitlement 不可达，旧组客数据不可迁移（legacy 根仍可逃逸多任务）；iCloud 云盘缺失或 hotd0g 被系统封时逃逸分类失败。
验证：本地静态自检；无编译器、守卫不本地执行，待 CI 与真机按验收清单验（进客不退 Seal→小房子回 Seal→再进客保活→切客→删客；微信/QQ 玻璃开→关→开三轮+图标）。

