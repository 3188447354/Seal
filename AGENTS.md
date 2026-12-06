# AGENTS.md — Seal 项目工作纪律与约束

> 本文件是跨工具、跨会话的项目规则（含换账号后继续工作的约定）。所有改动请先读这里；
> 「改动前自查清单」是硬门槛。
> 复盘台账（现象→根因→修复→涉及文件→验证状态）在 `DEBUG_LOG.md`，按日期倒序；
> 每次修 bug 或发现常犯坑位必须追加一条。`RELEASE_NOTES.md` 是每次发布的正文来源。
>
> 本文件取代原 `CODE_AUDIT_20260915.md`（其内容已并入 `DEBUG_LOG.md` 与 `docs/qa/`）。
> 文中所有「文件:行号」是写稿时的核对点，代码会变 —— 冲突时以代码为准，并回来更新本文件。

## 0. 项目本质

以**签名 / 安装 / 续签**三条链路为焦点（自签 iOS 应用工具 Seal）。改动常跨 Swift + Rust(Bridge) 两层，
Windows 本机**无法编译**，一切以云 CI 编译 + 真机回归为准。

## 1. 改动前必过自查清单（硬性，5 项缺一不可）

1. **做完结果会怎么样** —— 明确可验收的产出/行为变化。
2. **有没有遗漏** —— 边界、关联路径、未覆盖分支。
3. **会不会导致其他出错** —— 签名/续签/安装三环节尤其防互相牵连；回退/兜底是什么。
4. **规不规范** —— 与项目既有风格、Apple 官方规范一致。
5. **上游是否已有** —— Seal/AltStore/SideStore/jas/zsign 已有等价实现则优先对齐/复用，不自造轮子。
   🔴 **改签名 / 续签链路之前，必须先查 [`docs/upstream-alignment.md`](docs/upstream-alignment.md)** ✓
   —— 那里有**上游清单**、**对照台账**（对照过什么、结论、日期）和**拉取命令**。
   - **上游 = AltStore + SideStore**。SideStore 是 AltStore 的 fork，官方描述
     *"doesn't require an AltServer"* —— **与 Seal 的定位相同** ⇒ **它是最有参考价值的上游** ✓；
   - ⚠️ **Seal 的 git 历史被重建过**（659 个提交同一作者，历史里没有上游提交）
     ⇒ **与上游没有共同祖先 ⇒ `git merge` / `git rebase` 都不可用** ✗
     ⇒ 只能做**语义对照**：读上游对应文件、比**做法**、把结论写回台账 ✓；
   - **对照结论有两种，都要记**：「**跟**」（上游更对 ⇒ 按 Seal 结构改造，不是照抄 ✓）
     与「**不跟**」（Seal 已更好 / 上游没有 ✓）—— 后者同样省钱（避免去修没坏的东西 ✓）。

## 2. 代码规范

- **绿色基线**：离开工作区的改动必须能编译通过，绝不留下「调用了未定义函数/字段」的中间态。
- **最小改动**：只改目标所需，不顺手重构；根因修完即停。
- **根因不绕绕**：从真机日志定位根因再改，禁止 `--no-verify` 类绕行；现象→根因→修复→回归闭环。
- **抽屉 UI 规范**：改动任何 sheet/drawer 前先读 [`docs/design/drawer-guidelines.md`](docs/design/drawer-guidelines.md)，高度档位以 `SealDrawerHeightTier` 为唯一来源；不得在页面外另叠第二套 detent 或因内容有滚动就擅自升档。
- **大包内存纪律**：500MB+ 只流式处理（`unzipItem` 等），禁止整块载入内存。
  ✅ 两条历史遗留的非流式路径**已于 2026-09-28 逐行复核，确认都已改成流式**（旧记录称
  「改到它们时顺手改掉」，现已不成立，别再照旧记录去「顺手修」）：
  ① `AppFileStore.extractNestedIPAIfNeeded` 走 `archive.extract(_:to:)` 直接落盘
     （旧写法是 `Data` + `reserveCapacity(uncompressedSize)`，而 `uncompressedSize` 是包内
     **自填值** ⇒ 500MB+ 包选完即被 jetsam 杀掉）；
  ② `IPAParserService.isEncryptedBinary` 只流式读**主二进制前 4KB** 判 Mach-O 头
     （`archive.extract(entry) { chunk in if binaryData.count < 4096 { append } }`），
     不再 `extract` 整个主二进制。两条都有源码守卫（`nestedData` 不得出现于 parser 等）。
- **错误码规范**：一律 `ImportFailure(title/reason/recovery/code)`，code 用 `SEAL-<模块>-<类别><序号>`，
  唯一且带可恢复引导。改动错误分类前先跑 `Scripts/` 里的码清单核对（全仓已有 327 个码 / 29 个模块前缀）。
- **并发基线**：`Config/Base.xcconfig` 已开 `SWIFT_VERSION = 6.0` + `SWIFT_STRICT_CONCURRENCY = complete`。
  全仓在最严档下编译，新增 `@unchecked Sendable` 需要写清「谁在保护它」，不要靠它消警告。
  仓里已有 5 份手写锁保护的 continuation 盒（`ContinuationBox` / `HardTimeout.RaceState` /
  `BlockingCall.Outcome` / `AppleAccountClient.LegacyCallbackBox` / `AnisetteClient.InFlightGeneration`）——
  **不要再加第 6 份**，需要新盒时先看能否复用现有语义。

## 3. 三链路关键约束（改动必查）

### 签名
- 证书复用只允许剩余有效期 **> 7 天**（覆盖免费 profile 7 天寿命）：只判「当下未过期」会把次日到期的
  证书签进新包 → iOS 判「尚未验证」闪退。复用/新建各分支（快速路径列表命中、网络失败回退、
  慢速路径选中、账户证书、新建证书收尾）都要过 `SigningCertificateMaterialPolicy.reuseStatus` /
  `certificateReusable(_:)`。**网络失败回退本地证书也必须查有效期。**
  ⚠️ 其中「快速路径列表命中」与「网络失败回退」两支已（2026-09-29）**抽成纯函数**
  `SigningCertificateMaterialPolicy.fastPathReuseDecision(remoteSerials:targetSerialNumber:reuseStatus:)`
  —— `signingIdentity`（actor private 且含网络）原先无法单测的分支选择，现在三态（`.reuseFromActiveList` /
  `.reuseLocalWithoutList` / `.fallThroughToSlowPath`）可单测。先 `guard reuseStatus == .reusable` 的
  7 天门、再归一化（去前导零）比对 serial。
  ✅ **源码断言守卫 R102**（2026-09-28 补、2026-09-29 改）钉住纯函数调用点 + 纯函数本体（2 断言 + 2 变异）；
  单测在 `SigningCertificateMaterialPolicyTests`（4 条：列表命中需 serial + 7 天 / 命中仍过 7 天门 /
  回退也过 7 天门 / 空列表不算回退）。
- 序列号跨来源比对必须**归一化（去前导零/大小写）**，否则误判「证书已轮换」（`normalizedSerialNumber`）。
- 签名/续签处于 LocalDevVPN 环境，无法可靠自动重登 Apple；会话过期统一引导到「我的」页重新验证，
  **不要实现会触发 2FA 的签名页验证码路径**。
- 🔴 **证书轮换里「不能撤谁」这类豁免，先问「不允许的时候还有没有出路」**（2026-09-26，构建 47 真机）：
  免费团队只有 **1 个**活动证书槽位，而 Seal 自己的证书在覆盖安装后**必然**丢失本机私钥
  ⇒ 一旦把「运行中 Seal 正在用」的证书从轮换候选里剔除，账号就**永久**建不出新证书
  ⇒ 签任何 App 都报 `SEAL-CERT-204b`（3022），**整条签名 / 续签链路不可用** ✗
  （用户实测：签 LiveContainer / 微信 / 续签 Seal 三条路径全被同一道闸门拦死）。
  ⇒ 正确形态是**排好顺序 ＋ 说清后果 ＋ 准备恢复**（`SigningCertificateMaterialPolicy.rotationRank`
  把 Seal 的证书排最后 ＋ 撤销前 warning ＋ `resignAppsAffectedByCertificateRotation(includeSeal: true)`
  在本事务末尾重签重装），**不是「不做」** ✓。变砖的真凶是**自替换安装失败**
  （`SEAL-SELF-109`），不是撤销本身。
  ⚠️ 同族：`CertificateTakeoverPolicy` 的**规格**与它的单测也要同步改 ——
  「断言豁免存在」的单测会把死锁钉成契约 ✓。
- `SigningCoordinator` 里预拉起隧道的 `channelStart = Task { installChannel.start() }`：
  **这条已于 2026-09-26 逐行复核，确认不再是缺陷** —— 旧记录说「缓存命中提前 return / 抛错路径上
  不会被取消，会与安装阶段的 `start()` 并发」，两点都不成立：
  ① 紧邻的 `defer { channelStart?.cancel() }` 就挂在同一个 `do` 作用域上，提前 return 与 throw
     都会执行它；② `MinimuxerInstallChannel.start()` 本身是**单飞**的
     （`if let inFlightStart { return try await inFlightStart.value }`，「已有诊断在跑就加入它」）。
  ⇒ **别再照抄旧记录去「顺手修」它**；要动隧道启动，先读这两个位置。

### 安装
- 上传与安装必须在**同一条缓存 RemotePairing 会话**上（jas / IdeviceGateway 共同不变量）；
  跨会话一定 `MissingPackagePath`。
- **确定性拒绝必须立即终止、不得重传重试**，且「两张表同源」包含两层意思：
  1. **词表同源**：`isTerminalInstallError`（重试前判定）与 `installationFailure`（最终归类）
     必须是同一份词表。
  2. **取词同源**：两处必须用同一个函数从错误里取文本。历史上第二次踩坑就是词表一致、
     但重试侧用 `NSError` 桥接取词，而生产路径抛 `MinimuxerError.InstallApp(deviceError)`
     （该枚举只遵循 `Error` + `CustomStringConvertible`），桥接后 `ApplicationVerificationFailed`
     / `No space left` 等设备原文**全部丢失** ⇒ 500MB 整包被空推 3 轮。
     现在两处都经 `MinimuxerInstallChannel.diagnostic/errorDetail`，验收测试在
     `SealTests/Installation/InstallChannelDiagnosticClassificationTests.swift`。
- 新增错误名时 grep 上面两处，一次改全。
- **错误码 → 按钮动作必须用显式码集合**（`InstallFailureActionPolicy`），禁止
  `hasPrefix("SEAL-INSTALL-71"/"72"/"73")` 这类数字区间：区间会把 `SEAL-INSTALL-738`
  （上一笔安装仍在跑）与 `737`（事务未就绪）算成「重新签名」，把 `702t`（超时 ≠ 失败）
  算成「重新安装」—— 一次点击就造出并发 installd。
- 存储不足（`No space left`/`ENOSPC`/`code 28`）显示「设备存储空间不足」而非 WiFi 提示；
  iOS 拒绝用「知道了」按钮、立即终止、不重试。
- **超时 ≠ 失败**：`Minimuxer.stageAndInstall` 是同步阻塞 FFI、无取消机制，上层超时只是不再等待，
  底下很可能还在装。所以超时不得自动重试、`cancelsWorkOnTimeout: false` 的路径不得连带取消工作。
- 未配对 / 未信任 / 握手失败 / 隧道不可达必须由 `classifyDiscoveryFailure` 分开归类，
  不许一律显示成「检查 Wi-Fi/LocalDevVPN」。
- **有外层重试的地方，内层预算必须短**（2026-09-20 真机，构建 184）。就绪探测
  （`Minimuxer.ready()` / `fetchUDIDDetailed()`）跑在 `diagnose()` 的 36 轮重试循环里，
  却各自用 `Device.getFirstDevice()` 的默认轮询预算（**15 秒**）⇒ 真机上「验证中」卡
  **12 分钟以上**没有任何结论 ✗；而且**设备不可达时每轮都走满**（最坏路径 = 最常见路径 ✗）。
  现改为 `probeDeviceFetchTimeoutMs`（1 秒）＋ `ready()` 里**便宜判据提到最贵那步之前**
  ⇒ **约 20–60 秒**（隧道没通 ~20 秒；隧道通了、只差设备 ~56 秒）；
  守卫 **R61** 按**下标顺序**钉住（只查「传了短预算」会被上游顺序骗过去 ✗）。
  ⚠️ **`offThread(seconds:)` 到点就返回，但里面不会停**（`BlockingCall` 明文写着「FFI 仍在后台跑完、
  结果被丢弃」）⇒ 于是有两件事要分开算：
  ① **等待** = 「外层有界等待」与「内层预算」中的**较小者**（`isReady()` 外面就套着
  `offThread(5 秒)` ⇒ 修复前每轮只等 5 s ＋ 500ms 睡眠 = **5.5 s** ⇒ 名义上限 **≈ 3.4 分钟**，
  那 15 秒**从来没有延长过等待**）；
  ② **代价** = 每轮**丢掉一个还在跑 15 秒的后台阻塞调用**，它一直占着 Swift 协作线程池的线程，
  把后续 `Task.sleep` 与计时器的恢复一并推迟 ⇒ 这才是实测 **12 分钟以上**（≈ 每轮 20 秒）
  的来源 ✓。**修复的关键那一刀是把它缩到 1 秒**，不是那点算术。
  ⚠️ 还要**逐行读控制流、确认哪些调用真的会到达** ——「可能很贵的调用」≠「一定会被调用」
  （`readyDeviceIdentifier()` 第一行是 `guard await isReady() else { return nil }` ⇒
  `ready()` 为假时 `fetchUDIDDetailed()` 根本不会被调用）。
  **这个数字我改过三轮**（3.5 分钟 → 9–18 分钟 → ~9 分钟 → 名义 **3.4 分钟** / 实测 12 分钟以上），
  三轮错法都记在 `DEBUG_LOG.md` 同名条目里 —— **算墙钟前先读那段**。
- 🔴 **`Install.resetProvider()` 不是「死连接」的补救，全仓已清零**（2026-09-25）：
  它**只清 Swift 侧的 provider 对象、清不掉 Rust 的 RSD 会话缓存**（真正的补救是
  `Minimuxer.reset()` 里的 `RustIdevice.invalidateConnection()`）。它曾散落在
  `InstalledAppDeviceVerifier.isInstalled` 与 `MinimuxerInstallChannel.installPushedIpa`
  （安装前 ＋ 重试前）共**三处**，注释理由都是「避免用死连接」—— **同一个被证伪的理由**。
  而且它会拆掉可能仍在服务的安装连接（R05）；在 `installPushedIpa` 里还可能正是
  「两段之间会话被重建 ⇒ installd 报 MissingPackagePath」的来源。守卫 **R71①** 钉住
  （带缩进的实际调用形态；注释里的说明不算）。
- 🔴 **「问设备 → 按答案删本地数据」必须「先问完再动手」**（2026-09-25）：
  `reconcileInstalledAppsWithDevice` 曾**边问边删** ⇒ 通道**在循环中途**变坏
  （第 1 条已判「设备上没有」并删掉、第 2 条才抛错）就会**删一半**。
  改成先收集 `missingOnDevice`、全部问完再统一删；中止即**一条都不删**，
  文案必须写明「本轮未删除任何记录」。守卫 **R71③**。
- ⚠️ **`refreshInstalledApps(userInitiated:)` 的默认值必须是 `false`**（2026-09-25 改）：
  设备查询失败在「刚启动、通道还没就绪」时是**预期**现象（构建 37 真机：三次
  `SEAL-INSTALL-707` 全落在冷启动 / 自替换重启后的十几秒内，同会话稍后自愈）
  ⇒ 默认值要在「不打扰用户」那侧，想弹阻断式提示必须**显式**传 `true`。守卫 **R71②**。

### 续签
- 🔴 **「只更新描述文件」的准入有两条通道，缺一条就等于没有**（2026-09-26，构建 46 真机）：
  ① **记录通道** `ProfileOnlyRenewalPolicy.evaluate(app:)` —— 要求持久化记录里的签名身份 /
     目标记录 / 已装产物齐全；
  ② **实时身份通道** `evaluate(app:liveIdentity:)` —— 以**运行产物**为准
     （`SelfAppMetadata.current()` 读运行包 CMS 身份，对齐上游 SideStore
     `CertificateManager.getSigningCertificate(at: Bundle.Info.activeBundleURL)`）。
  ⚠️ 只有 ① 时，**Seal 自身永远不合格**：它的记录由 `SelfAppRegistrar` 维护，而它**从不写**
  `signedDeviceIdentifier` / `signingTargets` / `signedIPARelativePath`（⇒ `hasSignedArtifact`
  恒为 false）⇒ 2026-09-25 那次「不按身份排除 Seal」（R82）在真机上**一次都没生效过**，
  每次续签仍走完整重签 + 自替换。**判据要同时改准入与执行两侧**（守卫 R82③ + R84①③）。
  ⚠️ 实时身份**只在 `app.isSeal` 时读**：`SelfAppMetadata.current()` 读 `Bundle.main`，
  对第三方 App 用会读成 **Seal 自己**的身份（假阳性）。
- 🔴 **`SEAL-PROFILE-363` 只是诊断日志，不决定续签路径**（2026-09-26 起）。
  旧行为「设备端核验没明确通过 ⇒ 回落完整重签」是「续签全都要重装」的直接来源。
  上游 `refresh` 管线**根本不枚举设备描述文件**（`dumpProfiles` 在 SideStore 全仓只有设置页
  一处业务调用）；真正的安全网是**注入之后逐份读回**（`ProfileOnlyProvisioningProfileInstaller`
  → `SEAL-PROFILE-354`），注入没落地照样报错。守卫 R84④ 钉住「不得再 `useProfileOnlyRenewal = false`」。
- 🔴 **绝不自动撤销「运行中 Seal 正在用」的证书**（`SigningCertificateRotationGate`）。
  撤销后 Seal 只能靠自替换安装恢复，那一步失败 Seal 当场打不开（构建 38 变砖同因；
  构建 46 又重演了一次：撤销 → 重签 → 强制 exit(0) → `SEAL-SELF-109` → 续签中断）。
  上游 `CertificateProvisioningFlow` 里撤销**必须经用户确认**；本仓**没有**「撤 Seal 自己的证书」
  的确认入口（`revokeKeylessCertificatesAfterConfirmation` 会跳过 Seal 的证书）
  ⇒ 正确的选择是**不做**（剔除候选），不是「自动做完再补救」。守卫 R84⑥。
- 免费账号 3-app 上限是**设备级、跨不同 Apple ID/team 累计**；判据在
  `SigningCoordinator` 的设备级计数（`account.isFreeTeam`、排除付费账号应用、排除待装自身、`>=3`
  抛 `SEAL-APPID-DEVICELIMIT`）。
- 批量续签（`refreshAll`）调 `signAndInstall` 必须传 `bypassFreeAccountDeviceLimit: true`
  （覆盖已装应用不新增槽位）；单签 `runSigning` 默认 false，靠「继续绕过」按钮传 true。
- `refreshFailedItems` 只重试上一轮失败的 App，不是全量。
- 自替换成功与否**只能由安装后启动的新进程读真实落盘签名身份对账**（`SelfReplacementTransaction`），
  当前进程绝不自判成功；`requireRecovery` 保持 pending 是有意的（等下次启动再评估），
  但**任何永不满足的判据都不得留在 pending** —— 那会让 `create()` 永久抛 `alreadySubmitted`
  把自续签锁死（旧版 handoff 迁移就是这么修的：迁移即终态）。
- 批量结果持久化里 Seal 那一项必须是 `awaitingSealConfirmation`，由新进程的
  `SelfAppRegistrar` 读取真实运行包身份后才结算为 `completed`/`failed`；结算与
  `RefreshQueueStore` 恢复必须一起更新，绝不让旧进程预先宣布成功。
- 🔴 **「悬空引用」陷阱家族：凡「记录里的 `accountID` 是否等于当前账号」的判据，都必须先确认
  那个账号**还在不在账号库**里** —— `deleteAccount` 刻意保留应用绑定，而删过 Apple ID 再
  重新添加会**新建账号记录（新 UUID）**。家族已有**三处**：① 证书轮换的
  `candidate.accountID == accountID`；② `app.accountID ?? accountID`（悬空 UUID **不是 `nil`**，
  `??` 兜底永不执行）；③ `SigningCertificateSelectionPolicy.validateAccountAndTeam` 的
  `boundAccountID == account.id`（2026-09-25 构建 37 真机：只有 Seal 能续签，第三方一律
  `SEAL-AUTH-111` —— 因为 Seal 走 `isSeal` 分支，那条只比 Team、不比 UUID）。
  ⇒ **改一处不够**：判据集中到纯函数还不够，**消费它的每一道闸门都要跟着改** ——
  ①②的判据在 `RenewalAccountResolver`（守卫 R68）；③必须把**现存账号集合**
  （`knownAccountIDs`）传进去，按「仍在 ⇒ 拒绝（保护不丢）／已悬空 ⇒ 走同 Team 判据
  （换 Team 仍拒绝 `SEAL-AUTH-112`）」分流（守卫 R70）。
  动这类代码前先全仓 `grep -rn "accountID == account.id" Seal/` 找同类闸门，并**逐个判断
  「不等」在这里意味着什么** —— `installCachedSignedIPAIfPossible` 里那处不等就该**回落到
  重新签名**，是正确行为，**不要改**。

## 4. 描述文件 / 证书 / 日志

### 设备端描述文件
- 描述文件存在**手机系统 profile 存储**（profiled），经 misagent 枚举/删除，不属于任何 App 文件夹。
- misagent 返回 **CMS 签名包裹的二进制**，解析不了会落盘成 `unknown_N.plist`。
  `DeviceProfileCleaner` **不能按扩展名过滤**，所有文件都交给 `ProvisioningProfileReader`（内置解 CMS）
  识别，并按 UUID 去重（LockDown 路径同一 profile 会落 raw + plist 两份）。
- 清理**只按同一 Bundle ID 的 UUID 精准删，严禁删全部**（会误删其他 app 的 profile 致连锁闪退）；
  `protectedBundleIDs` 必填、扩展靠父 App 保留集合兜底，通道不可信时整轮 fail closed。
- 自替换路径的清理已改为**结算确认后**按 `keepProfileUUID` 精准清理
  （见 `SelfAppRegistrar`），与「安装前清理」是两种形态 —— 改之前先读当前实现是哪一种。
- 列目录失败必须与「设备上确实没有」区分开（置 `stage` / `firstError`），否则清理静默不生效、
  profile 继续堆积而日志看不出来。

### 日志
- 导出统一 `SealLogTextFormatter`：北京时间（Asia/Shanghai `yyyy-MM-dd HH:mm:ss`）+ 中文栏目。
- 容量环形 3000 条（2026-10-22 由 1000 提高：1000 条一天实丢 7066 条、签名全程留不住），
  满后滚动丢最旧并计数；导出头部注明「保留最近 N 条」。同内容日志在 120 秒窗口内
  按脱敏后原值合并计数（导出 ×N），逐项结果类永不合并（`LogDedupPolicy`，R145 钉住）。
- `SealLogStore` 每次 `flush()` 都镜像 `Seal-log.txt` 到 Documents（只镜像 error 会导致顺利操作无日志可查）。
- **写入与读取都要脱敏**：`append` 过 `LogPrivacyRedactor`，`entries()` 再过一层；
  `exportText()`（= 镜像到 Documents 的那份）也必须过，否则升级前遗留的未脱敏 JSON 会被原样导出。
- 日志导出/上报**不携带** keychain 凭据、Apple ID 明文。
  ✅ **2026-09-28 已清干净**：`DEBUG_LOG.md`、`docs/qa/`、源码注释与测试夹具里遗留的
  真实 Apple ID 邮箱（1 处）与真实 Team ID（11 个、共 109 处）已全部改写成
  **等长合成占位符**（`TEAM000001`…`TEAM000011`，10 位大写字母数字，与仓内既有的
  `TEAM123456` / `ABCDE12345` 同形）—— 等长是为了不破坏任何「长度 / 格式」假设，
  每个真实值映射到**固定**的占位符是为了保住文档里「有几个不同 Team」这类结论。
  ⇒ **新增文档 / 测试夹具 / 注释一律用占位符**，不要再抄真机日志里的真值；
  `sunuannian1` 只允许以**仓库地址**（`sunuannian1/Trae-seal`）形态出现。
- `NSLog`（`AnisetteDataProvider.debugLog`、`MinimuxerInstallChannel` 设备标识失败）绕过脱敏与环形缓冲，
  只准打服务器地址/字节数这类无凭据内容；新增 `NSLog` 前先想清楚它会不会带出敏感值。

## 5. 验证纪律

- **真机优先**：涉及安装/installd 的改动必须走回归样本真机验证（见 `docs/qa/device-regression-checklist.md`）；
  单测/编译通过 ≠ 可用。
- **自证**：不声称「已修复/已完成」直到有验证证据。
- 🔴 **守卫 PASS ≠ 能编译**（2026-09-28 实证）：`verify-release-safety.py` 是**纯静态文本
  断言**，不编译 Swift；`build-package` job **不编译测试 target** ⇒ 改了 `SealTests/**`
  之后，**只有 `swift-regression` 能暴露编译错误**。那次 `Int(3.9 * 86_400)` 传给
  `addingTimeInterval`（要 `Double`）就是这么漏过去的：守卫 776 checks 全绿、
  `build-package` ✓，`swift-regression` ✗。**别拿「守卫全绿」当「可以发布」**。
- **纯函数化才能测**：判据落在 actor / 网络 / `#if !targetEnvironment(simulator)` 里就测不到。
  新增不变量时把判定抽成可单测的纯函数（`errorDetail`/`isTerminalInstallError`/
  `InstallFailureActionPolicy` 都是这么挪出 `#if` 的），并补一条守卫测试。
- 🔴 **写守卫时最容易犯两种「静默恒假」的错**（2026-09-26 一轮里同时踩到两条）：
  ① 判「源码里不得出现某写法」时**忘了 `strip_comments`** —— 注释里引用了那个写法，
     于是断言恒假。`strip_comments()` 保留字符串字面量，所以 `code: "SEAL-XXX"` 这类判据不受影响；
  ② 判据里写了一条**被 Swift 折行拆开**的连续字符串（例如
     `SigningCertificateRotationGate\n    .candidatesExcludingRunningSealCertificate(`）
     ⇒ 恒假。**先 `grep` 确认那串在文件里真的连续存在**。
  同族：`section()` 的 start/end marker 也必须先用 `grep` 核对（Read 工具会截断长行，
  照抄截断后的文本必然失配）。
  ⇒ 守卫**一律交给 CI 跑**（见第 7 节），**本地不再执行**。

## 6. 版本与发布

- Seal 当前版本序列从 `0.1.0` 开始；每次讨论确定并准备发布的迭代按补丁位递增：`0.1.1`、`0.1.2`，依此类推。主 App 与 Live Activity 扩展的 `MARKETING_VERSION` 必须同步。
- 普通应用页面只显示营销版本，不显示构建号。Seal 的 `CFBundleVersion` 每个版本固定为 `1`；CI run number 只用于流水线追踪，不写入 App。
- 凡「需发版让用户可检测到」的代码更新，必须 bump `MARKETING_VERSION`（`project.yml` 的 Seal 主 target 及 Live Activity 扩展）。
- 内置更新比较 `CFBundleShortVersionString` 与 Release `tag_name`（支持 `0.1.13`/`v0.1.13` 前缀），
  Release tag 必须与 `MARKETING_VERSION` 对齐，否则检测不到。
  `CURRENT_PROJECT_VERSION` 固定为 `1`，不得由 CI run number 覆盖。
- 发布正文来自 `RELEASE_NOTES.md`；两份工作流的 publish 步骤已加存在性判空，缺文件直接失败并给注解。
- 跨仓库发 Release（源 `sunuannian1/Trae-seal` → 目标 `sunuannian1/Seal-Releases`）**不传 `--target`**，
  否则用源仓库 SHA 会 422（`target_commitish invalid`）。
- 🔴 **官网 `ios.sealsign.eu.cc` 不会自己刷新**：它是**静态站**，前端只在清单
  （`./data/release.json`）加载**失败**时才调同步接口 ⇒ 清单一旦存在就永不自动同步 ✗。
  2026-09-20 → 09-30 官网一直停在旧版本就是因此（用户 09-30 问「为什么我这里面没有更新为最新的」）。
  ⇒ 两份发布档的 `publish-release` job 末尾都加了 `Sync official site changelog`
  （`POST https://ios.sealsign.eu.cc/api/update.php?action=sync`，幂等、失败只告警不阻断发布），
  由守卫 **R111** 钉住。⚠️ **手动 `gh release create` 发版不会走这条** ⇒ 手发之后必须自己调一次：
  `curl -sS -X POST "https://ios.sealsign.eu.cc/api/update.php?action=sync"`
  （⚠️ 服务端拉 GitHub **未认证** API，限流 60 次/小时/IP）。
- 更新链路校验（2026-10-22 更新，取代旧「只校验 tag 与版本串」口径）：除 `tag_name`
  与 IPA 版本串交叉校验外，下载器在落盘后、返回前会拉 Release 的 `.sha256` 资产
  流式比对，缺失/不符都 fail closed（`SEAL-UPDATE-DL-506`，由 R107②/R138④ 钉住）；
  View 侧校验资产为 nil 时同样判失败、不放行。

## 7. CI / 工程约束

- `ios.yml` 完整档：RustBridge 一致性 + UI 回归 + 签名测试，大改动走它。
  `ios-release.yml` 发布档：Release 编译 + 发布。`ios-fast.yml` 是 `main` 的快速出包档
  （注意它用 **Debug** 配置且不跑守卫与测试）。
- **触发方式**：`ios.yml` 除 PR 外，推到非 `main` 分支且改动命中相关路径会自动跑完整 CI；
  push 只运行 CI，**不发布 Release、不同步官网**。只有手动 `workflow_dispatch` 并显式设
  `publish_release=true`，且 `build-package`、`swift-regression`、`signer-tests` 全部通过后才发布并同步官网；
  `ios-release.yml` 快速发布档也只允许手动触发。
  每次要发布的新版本先递增 `MARKETING_VERSION` 并更新 `RELEASE_NOTES.md`；重复 tag 会由发布步骤拒绝。
  这些条件由 `Scripts/verify-release-safety.py` 静态守护（含变异自检）。
- **时间预算**：`ios.yml` 拆成 3 个并行 job —— `build-package` / `swift-regression` / `signer-tests`，
  墙钟取 max 而非 sum（实测 9m38s）。**不要加「按路径判定是否跑测试」的闸门**（曾实测无收益且承担漏跑风险）。
  ⚠️ 2026-09-19：`signer-tests` 由 `rork-sign-tests` **改名而来** —— 签名器换成上游
  `SideSign` + `CodeSignKit` 后 `Vendor/rork-sign` 已删除，该 job 改为测签名内核
  **`Vendor/CodeSignKit`**（守卫 R56 钉住它的存在与 `working-directory`）。
  ⚠️ 2026-09-20 **收窄**：**不再**测 `Vendor/SideSign` ✗ —— 它的测试**上游自己就编译不过**
  （缺 `import Foundation`），而剩下的用例只测 `Device` 模型与 `Archive` 往返，
  **Seal 完全不用 `SideSign.Archive`** ⇒ 零价值 ⇒ 按「不要打补丁」删掉那一步
  （连同 `Tests/` 与 `Package.swift` 的 `.testTarget` ✓）。
- `publish-release` 的 `needs` **必须包含 `swift-regression`**。
- **构建 App 的 job 必须跑 `ensure-rustbridge.sh`**，否则会链接到落后的 `RustBridge.xcframework`，
  报一堆 `_rust_bridge_*` undefined symbols。⚠️ 守卫目前只钉住 `ios.yml` 的两个 job，
  `ios-release.yml` 与 `ios-fast.yml` 无断言 —— 改这三档时人工确认。
- CI 失败原因必须能在不登录的情况下看到（`tee` 到 `build/TestLog.txt` + `::error::` 注解）。
- CI 缓存「Refresh local SPM binary artifacts」只清 `SourcePackages/checkouts`，
  **不许 rm 整个 SourcePackages**（会删掉 OpenSSL.xcframework → `openssl/err.h not found`）。
- CI 校验 `IPHONEOS_DEPLOYMENT_TARGET=17.4`（2026-09-24 起最低支持 iOS 17.4，禁止 16.0–17.3.1）；
  改部署目标时同步查三份 workflow 的断言 + `Config/Base.xcconfig`（共 9 处，守卫 R69 已钉）。
- 🔴 **守卫一律交给 CI 跑，本地不再执行**（2026-09-28 用户指令：「以后不本地了，修改完没问题直接推」）：
  `ios.yml` 与 `ios-release.yml` 都有 `python3 Scripts/verify-release-safety.py`（**含变异自检**）⇒
  改工作流触发条件、加/改守卫之后**直接推**，看 CI 结果即可。
  ⚠️ `ios-fast.yml` **不跑守卫**（它是 Debug 快速出包档）⇒ 别拿它当验收。

## 用户交付约定（2026-11-02）

- 同一任务中已确认且属于本次范围的问题，先完成修复并通过验证，再生成和交付 IPA。代码验证和实机验证分别说明。
- 每次交付新测试 IPA，四段版本号最后一位必须递增；不得用相同营销版本号交付另一个新包。代码修改的 Release 编译通过后直接打包，除非用户明确要求只编译或暂不打包。
- 版本号逐包递增，构建号固定为 `1`：每次交付新 IPA 必须递增四段版本号最后一位，主 App 与所有嵌入扩展的营销版本同步；`CFBundleVersion` 始终为 `1`。CI run number 仅作流水线元数据，不参与 App 版本字段。最近已交付测试包为 1.0.3.260（构建号 1），下一包为 1.0.3.261（构建号 1）。
- 继续使用统一打包脚本的 SEAL_TEST_VERSION 参数，并在新包构建与包结构检查成功后清理旧测试包。
- 交付 IPA 时，在打包和校验完成后用 `open -R` 在 macOS 访达打开产物文件夹并选中 IPA。回复中附上具体 IPA 的绝对路径链接。
- 每次向用户交付本地文件（包括 PHP、IPA 和其他产物），完成验证后用 `open -R` 在 macOS 访达打开对应文件夹并选中交付文件。交付目录本身时直接用 `open` 打开该目录。
