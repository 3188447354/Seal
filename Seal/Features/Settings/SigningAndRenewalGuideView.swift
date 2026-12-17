import SwiftUI

enum SealFirstRunEntry {
    static let storageKey = "firstRun.status"
    static let welcome = "welcome"
    static let returningUser = "returningUser"

    static func shouldOfferAfterConsent(previousAgreementVersion: Int, status: String) -> Bool {
        previousAgreementVersion == 0 && status.isEmpty
    }
}

enum SealFirstRunStep: String, CaseIterable {
    case account, pairing, renewSeal, importIPA, install, guide

    var title: String {
        switch self {
        case .account: "添加 Apple ID"
        case .pairing: "设备配对"
        case .renewSeal: "首次续签 Seal"
        case .importIPA: "导入 IPA"
        case .install: "签名并安装"
        case .guide: "添加快捷指令"
        }
    }

    var number: Int { (Self.allCases.firstIndex(of: self) ?? 0) + 1 }

    /// 每步的操作提示。文案与真实控件一一对应（按钮标题、菜单一律用界面原文），
    /// 应用页卡片与「我的」页横幅共用，避免两处说法不一致。
    func hint(usesPhonePairing: Bool) -> String {
        switch self {
        case .account:
            "已打开「添加账号」页：填写 Apple ID 与密码，点「添加账号」完成验证。"
        case .pairing:
            usesPhonePairing
                ? "在「设备」页点「开始设备配对」，按页面显示的系统设置路径完成确认。"
                : "用电脑导出配对文件，回到「设备」页导入，再按提示验证连接。"
        case .renewSeal:
            "点击高亮的 Seal，再点「续签 Seal」。若证书名额已满，点「恢复签名」，可导入已有开发证书。覆盖安装完成后重新打开 Seal。"
        case .importIPA:
            "点击右上角高亮的「导入应用」按钮，选「从文件导入」，选中要安装的 IPA。"
        case .install:
            "在「待安装」中点击高亮的应用，在签名面板底部点「签名并安装」，等待安装完成。"
        case .guide:
            "添加后，在「快捷指令」App 里选好回环 VPN，再手动运行一次。"
        }
    }
}

struct SealFirstRunFocus: Equatable {
    let step: SealFirstRunStep
    let appID: UUID?
}

private struct SealFirstRunFocusKey: EnvironmentKey {
    static let defaultValue: SealFirstRunFocus? = nil
}

extension EnvironmentValues {
    var sealFirstRunFocus: SealFirstRunFocus? {
        get { self[SealFirstRunFocusKey.self] }
        set { self[SealFirstRunFocusKey.self] = newValue }
    }
}

extension View {
    /// 首次设置高亮：主题色描边 + 右上角步骤序号徽标，让「高亮」与「第几步」一一对应。
    /// 描边与徽标都画在**框内**：应用列表的分页容器（NativeAppsPager）每页是独立的
    /// UIHostingController，默认裁剪越界内容 —— 原先 `.padding(-3)` 外扩的描边
    /// 在待安装 / 已安装列表的左右两侧被整段裁掉（「两边描边线看不到」）。
    func sealFirstRunHighlight(
        _ enabled: Bool,
        step: SealFirstRunStep? = nil,
        radius: CGFloat = 14
    ) -> some View {
        overlay {
            if enabled {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(Color.sealAccent, lineWidth: 2)
                    .padding(2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                if let step {
                    Text("\(step.number)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .frame(width: 17, height: 17)
                        .background(Circle().fill(Color.sealAccent))
                        .overlay(Circle().strokeBorder(.white, lineWidth: 1))
                        .padding(2)
                        .offset(x: -2, y: 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

enum SealPairingGuide {
    static let connectionRequirements = "首次配对请连接 Wi‑Fi 并开启回环工具。"

    static let computerSteps = [
        "用数据线连接 iPhone 和电脑，解锁手机。出现「信任此电脑」时点「信任」。",
        "在电脑上打开 iLoader，在「管理配对文件」中导出，再存到「文件」→「我的 iPhone」。",
        "连接 Wi‑Fi，开启回环工具。打开「我的」→「设备」，点「导入配对文件」，选中刚保存的文件。"
    ]
}

struct SigningGuideArticle: Identifiable, Sendable {
    struct LoopbackConfiguration: Identifiable, Sendable {
        let title: String
        let subtitle: String
        let filename: String
        let resourceName: String
        let fileExtension: String
        let note: String

        var id: String { filename }

        init(_ title: String, _ subtitle: String, filename: String,
             resourceName: String, fileExtension: String, note: String) {
            self.title = title
            self.subtitle = subtitle
            self.filename = filename
            self.resourceName = resourceName
            self.fileExtension = fileExtension
            self.note = note
        }

        func bundledURL(in bundle: Bundle = .main) -> URL? {
            bundle.url(forResource: resourceName, withExtension: fileExtension,
                       subdirectory: "LoopbackConfigs")
        }
    }

    struct Answer: Sendable {
        let question: String
        let text: String

        init(_ question: String, _ text: String) {
            self.question = question
            self.text = text
        }
    }

    let title: String
    let steps: [String]
    let answers: [Answer]
    let keywords: String
    let addsShortcut: Bool
    let loopbackConfigurations: [LoopbackConfiguration]
    let topics: [SigningGuideArticle]
    var id: String { title }

    init(_ title: String, _ steps: [String] = [], answers: [Answer] = [],
         keywords: String = "", addsShortcut: Bool = false,
         loopbackConfigurations: [LoopbackConfiguration] = [], topics: [SigningGuideArticle] = []) {
        self.title = title
        self.steps = steps
        self.answers = answers
        self.keywords = keywords
        self.addsShortcut = addsShortcut
        self.loopbackConfigurations = loopbackConfigurations
        self.topics = topics
    }
}

struct SigningGuideGroup: Identifiable, Sendable {
    let title: String
    let articles: [SigningGuideArticle]
    var id: String { title }

    init(_ title: String, _ articles: [SigningGuideArticle]) {
        self.title = title
        self.articles = articles
    }
}

enum SigningGuideCatalog {
    static let addShortcutTitle = "添加快捷指令续签"
    private static let editShortcut = "打开「快捷指令」App，在「所有快捷指令」里点「Seal 自动续签」卡片上的「…」。"

    static let shortcut = SigningGuideArticle("添加快捷指令", [
        "点「\(addShortcutTitle)」，在分享菜单选「快捷指令」，确认添加。已有旧版时选「替换」。",
        editShortcut,
        "在「连接」和「断开」两处选同一个回环 VPN，保存修改。",
        "点「Seal 自动续签」卡片运行一次，按提示允许访问「设置」。"
    ], answers: [
        .init("指令名末尾多了数字？", "只保留一份新版，名称改为「Seal 自动续签」。"),
        .init("签名或续签后想保留 VPN？", "关掉指令顶部的「签名或续签成功后自动断开 VPN」。默认开启，确认安装成功或全部续签成功后才会断开。"),
        .init("只有蜂窝网络？", "指令会暂时关闭蜂窝数据。中途停止后，记得检查蜂窝数据是否已恢复。")
    ], keywords: "添加自动续签快捷指令 编辑快捷指令 捷径 自动断开VPN 回环工具", addsShortcut: true)

    static let loopbackConfigurations = [
        SigningGuideArticle.LoopbackConfiguration(
            "小火箭", "Shadowrocket", filename: "Seal-小火箭.conf",
            resourceName: "Seal-小火箭", fileExtension: "conf",
            note: "导入后打开「包含路由 10.7.0.1/32」，再选择配置模式。"
        ),
        SigningGuideArticle.LoopbackConfiguration(
            "Clash Mi", "独立回环配置", filename: "Seal-ClashMi-Loopback.yaml",
            resourceName: "Seal-ClashMi-Loopback", fileExtension: "yaml",
            note: "导入后开启 TUN。此配置只负责回环，不需要订阅或节点。"
        )
    ]

    private static func jitGuide(phonePairing: Bool, tunnel: String) -> SigningGuideArticle {
        let pairing = phonePairing
            ? "在「我的」→「设备」点「开始设备配对」，按提示完成配对。"
            : "在「我的」→「设备」点「导入配对文件」。没有文件时，先看「快速开始」里的「设备配对」。"
        return .init("启用 JIT", [
            "在「我的」→「设备」确认已配对。还没配对？先看「快速开始」里的「设备配对」。",
            tunnel,
            "打开「应用」→「已安装」，点开需要 JIT 的应用。",
            "轻点应用名右侧的闪电按钮，等待应用启动。首次可能要下载开发者镜像，请保持联网。"
        ], answers: [
            .init("哪些应用需要 JIT？", "有些模拟器需要 JIT（即时编译）才能运行或加速。应用没要求就不用开。"),
            .init("怎么确认已经开启？", "如果应用能显示 JIT 状态，以应用内的提示为准。闪电变金色时可能还在连接。失败时回到 Seal 查看提示。"),
            .init("每次都要开吗？", "切到后台再回来通常不用。彻底退出应用、系统结束应用或设备重启后，需要重新启用。")
        ], keywords: "开启JIT JIT教程 JIT怎么用 使用JIT 即时编译 模拟器 调试 闪电 StikDebug", topics: [
            .init("看不到闪电或 JIT 启用失败", answers: [
                .init("应用名旁没有闪电", "在「已安装」下拉刷新，再点开应用。已过期的应用先续签或重新签名。只有确认应用允许调试时才会显示闪电。Seal 自身不显示。"),
                .init("怎么检查调试权限？", "打开「我的」→「签名证书」，选好账号或付费证书。点证书旁的「…」→「查看全部权限」，在对应的描述文件里找「允许调试应用」。若未授权，换用允许调试的描述文件重新签名并安装。"),
                .init("只有设备绑定，没有配对", "仅绑定 UDID 无法启用 JIT。" + pairing),
                .init("提示「无法准备 JIT」", "到「我的」→「设备」检查配对。需要脚本的设备还需要远程配对（Remote Pairing）。"),
                .init("提示需要开发者模式", "打开系统「设置」→「隐私与安全」→「开发者模式」，按提示重启设备并确认开启。"),
                .init("连接超时或镜像下载失败", "不要连续点闪电。检查网络，在「我的」→「设备」确认「回环隧道」显示「已连接」，稍后再试。"),
                .init("提示「系统拒绝附加调试器」", "先停止其他工具对这个应用的调试，确认应用允许调试后再试。"),
                .init("应用已打开，仍提示需要 JIT", "先确认应用版本支持当前系统。iOS 26 及以上还需要应用本身适配。若开发者指定了脚本，按「导入和切换 JIT 脚本」操作。")
            ], keywords: "没有闪电 不显示闪电 JIT失败 无法启用JIT 调试失败 设备响应超时 开发者镜像下载失败 E96"),
            .init("导入和切换 JIT 脚本", [
                "在「应用」→「已安装」点开应用，长按闪电按钮，点「管理脚本」。通常选「自动选择」即可。",
                "需要自定义脚本时，点「导入」，选择应用开发者提供的可信 .js 文件。",
                "导入后，点脚本名称，确认来源后点「使用」。",
                "回到应用操作页，轻点闪电按钮。Seal 会记住这个应用的选择。"
            ], answers: [
                .init("长按没有菜单？", "无需脚本的设备直接轻点闪电即可。"),
                .init("怎样切换内置脚本？", "长按闪电，直接选择脚本就会启动应用。只想保存选择，先点「管理脚本」，再点脚本名称。"),
                .init("脚本导入不了？", "请用 UTF-8 编码、大小不超过 1 MB 的 .js 文件。文件名不能与内置脚本重名。"),
                .init("怎么管理自己的脚本？", "点「新建」可编写脚本。点脚本旁的「…」可编辑、分享或删除。编辑或删除后，使用它的应用会恢复「自动选择」。")
            ], keywords: "管理脚本 自定义脚本 导入脚本 换脚本 自动选择 通用脚本 旧版脚本 Geode maciOS"),
            .init("用快捷指令启用 JIT", [
                "先在 Seal 的「应用」→「已安装」里点开应用，确认有闪电按钮。",
                "打开系统「快捷指令」，点「＋」，搜索「启用 JIT」，选 Seal 提供的操作。",
                "点操作里的「应用」，选择目标应用，保存指令。",
                "连接回环 VPN，运行刚保存的指令。"
            ], answers: [
                .init("找不到应用？", "回到 Seal，下拉刷新「已安装」，再点开应用核对闪电按钮。若重新安装后改过 Bundle ID，请在指令里重新选择应用。")
            ], keywords: "JIT快捷指令 JIT捷径 快捷指令JIT"),
            .init("在 LiveContainer 中使用 JIT", [
                "确认设备已配对并连接回环 VPN。在 LiveContainer 的「设置」→「JIT」选择「StikDebug」。",
                "长按容器里的应用，进入「设置」，开启「Launch with JIT」（使用 JIT 启动）。",
                "从 LiveContainer 启动这个应用。跳到 Seal 后等调试完成。若没有自动返回，手动切回原来的 LiveContainer。"
            ], answers: [
                .init("为什么选 StikDebug？", "Seal 可以接收这种启动请求。若同时装了多个支持它的工具，请确认系统这次打开的是 Seal。"),
                .init("需要指定启动脚本？", "长按容器里的应用，进入「设置」→「JIT Launch Script」，选择与 Seal 内置脚本匹配的文件。"),
                .init("提示「目标进程已变化」？", "回到原来的 LiveContainer，从里面重新启动目标应用。"),
                .init("提示没有可用的脚本？", "从 LiveContainer 启动时，只能使用 Seal 内置脚本。可选通用脚本、旧版脚本、Geode 或 maciOS。")
            ], keywords: "LiveContainer JIT 容器应用 LC 多任务 Launch with JIT StikDebug")
        ])
    }

    static func groups(phonePairing: Bool, builtInTunnel: Bool) -> [SigningGuideGroup] {
        let pairing = phonePairing ? [
            SealPairingGuide.connectionRequirements,
            "打开「我的」→「设备」，点「开始设备配对」。",
            PairingActivityAttributes.developerModePairingInstruction,
            "输入 Seal 显示的 6 位配对码，回到「设备」确认已配对。"
        ] : SealPairingGuide.computerSteps
        let tunnel = builtInTunnel
            ? "打开「我的」→「设备」，开启「内置回环」。"
            : "打开支持回环的 VPN 工具，选择回环配置并连接。"
        return [
            .init("认识签名", [
                .init("选 Apple ID 还是证书？", answers: [
                    .init("想免费安装？", "用普通 Apple ID。先配对设备，装好后在 7 天内续签。"),
                    .init("已有付费证书？", "导入证书后就能签名。常规安装不用配对，也不用每周续签。")
                ], keywords: "区别 对比 免费签 证书签"),
                .init("免费 Apple ID 能装几个？", answers: [
                    .init("一台设备能装几个？", "最多同时安装 3 个免费签名的应用。换账号也不会增加名额。"),
                    .init("Seal 占名额吗？", "免费签的 Seal 占 1 个，还能装 2 个。付费证书签的 Seal 不占这 3 个名额。"),
                    .init("能签几个？", "每个免费账号最多同时注册 10 个 App ID，每个有效 7 天。小组件等扩展也可能占名额。"),
                    .init("删掉应用就能再签吗？", "卸载能腾出安装位置。App ID 用完了，要等旧的到期。")
                ], keywords: "ID签 上限 数量 证书 3个 10个"),
                .init("付费证书能装几个？", answers: [
                    .init("能装几个？", "不受免费签名的 3 个名额限制。能装哪些应用，要看证书和描述文件允许的范围。"),
                    .init("这台手机能用吗？", "如果证书绑定设备，请先确认已登记这台手机的 UDID。在「我的」→「设备」长按 UDID 即可复制。"),
                    .init("能用多久？", "点开「已安装」里的应用查看有效期。到期或证书被撤销后，需要用有效证书重新签名。")
                ], keywords: "证书签 掉签 期限 限制 签几个")
            ]),
            .init("快速开始", [
                .init("添加 Apple ID", [
                    "打开「我的」→「Apple ID」，点右上角「＋」。",
                    "输入账号和密码，点「添加账号」。",
                    "如果提示双重认证，输入收到的验证码。"
                ], keywords: "登录 账号 添加ID"),
                .init("连接回环 VPN", [
                    tunnel,
                    "首次连接时，按提示允许添加 VPN 配置。",
                    "回到「我的」→「设备」，查看「回环隧道」状态。"
                ], keywords: "回环工具 连接VPN 隧道"),
                .init("回环工具配置", [
                    "先在下方选择与你使用的工具对应的配置文件。",
                    "导入配置后连接回环 VPN，回到「我的」→「设备」确认「回环隧道」显示「已连接」。",
                    "之后使用蜂窝签名或续签时，保持回环 VPN 连接。"
                ], answers: [
                    .init("配置文件会修改我的节点吗？", "不会。Clash Mi 文件只建立 Seal 需要的设备回环。小火箭文件保留当前节点策略，并补充 Seal 服务分流。"),
                    .init("两个文件都要导入吗？", "不用。按你正在使用的回环工具选择一个文件。")
                ], keywords: "回环配置 文件 小火箭 Shadowrocket ClashMi Clash Mi 10.7.0.1", loopbackConfigurations: loopbackConfigurations),
                .init("设备配对", pairing, keywords: "配对码 配对文件 开发者模式"),
                .init("免配对用证书签名", [
                    "需要 UDID 时，点「我的」→「设备」→「绑定设备」，允许下载。已有适用证书可跳到第 3 步。",
                    "打开「设置」→「已下载描述文件」，安装「Seal 设备绑定」。返回 Seal，长按 UDID 可复制。",
                    "点「我的」→「签名证书」→「付费证书」→「＋」，选择证书 ZIP，或分别选择 P12 和描述文件，点「导入证书」。",
                    "点「应用」→「＋」→「从文件导入」，选中 IPA。",
                    "在「待安装」点开应用，选付费证书，点「签名并安装」。"
                ], answers: [
                    .init("iOS 27 以下，没有电脑或配对文件怎么办？", "用付费证书签名，按上面的步骤操作即可。"),
                    .init("设备页已经有 UDID？", "长按即可复制。证书限制设备时，请确认描述文件已包含本机 UDID。"),
                    .init("绑定后还要配对吗？", "用付费证书常规安装无需配对。用 Apple ID 签名或续签，仍需配对。")
                ], keywords: "绑定设备 免配对 证书签名 UDID 没电脑 没配对文件 低版本")
            ]),
            .init("签名证书", [
                .init("导出 Apple ID 开发证书", [
                    "在原 Seal 打开「我的」→「签名证书」→「Apple ID」，选好账号。",
                    "找到要共用的证书，记下序列号。确认「本机私钥」显示「已保存」。",
                    "点证书右侧「…」→「导出证书」。默认密码是 1，建议改成自己的密码。",
                    "点「导出」，把 P12 文件存到「文件」App。"
                ], answers: [
                    .init("另一份 Seal 怎么用？", "按「导入 Apple ID 开发证书」操作。P12 包含签名私钥，请勿把文件或密码发给他人。")
                ], keywords: "共用 Apple ID 开发证书 导出证书 导出开发证书 导出私钥 P12"),
                .init("导入 Apple ID 开发证书", [
                    "在另一份 Seal 添加同一个 Apple ID，打开「我的」→「签名证书」→「Apple ID」。",
                    "选好账号，确认团队 ID 一致。点开序列号相同的证书，点「导入开发证书」。",
                    "点「P12 证书」，选择原 Seal 导出的文件，输入导出密码，点「导入」。",
                    "确认「本机私钥」显示「已保存」。"
                ], answers: [
                    .init("没有导入按钮？", "私钥已保存时无需再导入。证书已撤销或剩余有效期不超过 7 天时，请换用有效证书。"),
                    .init("换证后会同步吗？", "换证后需要重新导出和导入。撤销共用证书会影响两份 Seal。")
                ], keywords: "共用 Apple ID 开发证书 导入开发证书 导入证书 导入私钥 P12 复用 名额已满"),
                .init("导入付费证书", [
                    "打开「我的」→「签名证书」→「付费证书」，点右上角「＋」。",
                    "有压缩包就点「选择证书 ZIP」。如果文件是分开的，分别选 P12 证书和描述文件。",
                    "有密码就输入证书密码，点「导入证书」。"
                ], answers: [
                    .init("如何恢复 Seal 的备份？", "选择之前导出的 ZIP，输入导出时设置的备份密码。")
                ], keywords: "导入签名证书 导入证书 mobileprovision 压缩包 恢复备份"),
                .init("导出付费证书", [
                    "打开「我的」→「签名证书」→「付费证书」，选好要备份的证书。",
                    "点证书名右侧「…」→「备份证书与描述文件」。",
                    "设置备份密码，点「导出」，把 ZIP 存到「文件」App。"
                ], answers: [
                    .init("怎么重新导入？", "按「导入付费证书」操作。请妥善保管 ZIP 和备份密码。")
                ], keywords: "导出签名证书 导出证书 备份证书与描述文件 ZIP"),
                .init("查看 Apple ID 和证书权限", [
                    "打开「我的」→「签名证书」。",
                    "点「Apple ID」选账号，展开要查看的证书。\n如果用的是付费证书，点「付费证书」选好证书。",
                    "点证书名右侧的「…」→「查看全部权限」。",
                    "有多份描述文件时，点顶部的名称切换，核对应用的 Bundle ID。"
                ], answers: [
                    .init("怎么看 App Groups？", "找到「通过 App Groups 共享数据」，看下方有没有应用需要的完整组名。长按这一项可以复制。"),
                    .init("显示「已授权」就能开 JIT 吗？", "「允许调试应用」显示已授权，表示描述文件允许调试。到「应用」→「已安装」点开应用，看到闪电按钮就能尝试启用 JIT。"),
                    .init("提示「暂无匹配的描述文件」？", "Apple ID 自签需要本机有对应的描述文件。还没签过，先用这个账号签名一次。\n付费证书请检查导入的描述文件是否与证书匹配。")
                ], keywords: "查看全部权限 查看权限 Apple ID 权限 ID权限 自签权限 付费证书权限 签名权限 描述文件权限 App Groups AppGroup 应用组 共享容器 调试权限 get-task-allow")
            ]),
            .init("签名与安装", [
                .init("导入 IPA", [
                    "打开「应用」，点右上角「＋」。",
                    "点「从文件导入」，选中 IPA 文件。",
                    "回到「待安装」查看应用。"
                ], answers: [
                    .init("只有下载链接？", "点「＋」→「从链接导入」，粘贴 IPA 下载地址。"),
                    .init("已安装的应用怎么补导 IPA？", "在「已安装」长按应用，点「查看详情」。如果底部有「导入 IPA」，点它选择对应的原始安装包。")
                ], keywords: "安装包 补导IPA 缺少IPA"),
                .init("签名并安装", [
                    "打开「应用」→「待安装」，点开要安装的应用。",
                    "确认选中的 Apple ID 或付费证书。",
                    "点「签名并安装」。如果系统弹出确认框，点「安装」。",
                    "安装完成后，到主屏幕打开应用。"
                ]),
                .init("使用证书的 Bundle ID 签名", [
                    "通常保留应用原来的 Bundle ID（包名）。如果应用要求包名与证书的描述文件一致，再按以下步骤切换。",
                    "打开「应用」→「待安装」，点开应用，选好付费证书。",
                    "点「Bundle ID」→「使用证书的 Bundle ID 签名」，Seal 会自动填入，无需手输。\n有多个 ID 时，点「选择证书的 Bundle ID」，选应用要求的那一个。",
                    "核对 ID，点「保存」，再点「签名并安装」。"
                ], answers: [
                    .init("提示「请修改 Bundle ID 或更换证书」？", "比如「阅读」要求用 com.example.reader，就选这个 ID。找不到对应的 ID，请换用匹配的证书和描述文件。"),
                    .init("没看到填入按钮？", "先选付费证书。Apple ID 自签、包名已匹配，或描述文件只提供通配符（如 com.example.*）时，不会显示这个按钮。"),
                    .init("怎么换回原来的 ID？", "填入证书的 ID 后，按钮会显示应用名。以「阅读」为例，点「使用阅读的 Bundle ID 签名」→「保存」。"),
                    .init("改完还提示缺少 App Group？", "Bundle ID 和共享组是两项设置。选择付费证书后，保留「App Group」的「自动匹配」。如果出现推荐组，确认应用可信后点「确认并签名」。有指定组名时，点「App Group」选中对应的组，点「保存」再签名。"),
                    .init("覆盖更新要改吗？", "不用。沿用原签名团队和 Bundle ID。换了 ID 就无法覆盖原应用。")
                ], keywords: "使用证书BundleID 证书包名 固定包名 指定包名 应用标识 修改BundleID BundleID不匹配 一键填入 恢复原包名 缺少AppGroup 自动匹配 手动选组"),
                .init("更新或降级应用", [
                    "先备份重要数据，再导入想安装的版本。",
                    "如果提示选择导入方式，选「导入并覆盖安装」。",
                    "在「待安装」点开应用，沿用原签名团队和 Bundle ID。",
                    "点「签名并安装」。"
                ], keywords: "旧版本 升级 覆盖 自更新")
            ]),
            .init("应用管理", [
                .init("分享 IPA", [
                    "在「待安装」或「已安装」长按应用，点「分享 IPA」。",
                    "选择要分享的应用，或点「存储到“文件”」。"
                ], answers: [
                    .init("软件源里的应用怎么分享？", "长按源里的应用，点「分享 IPA」或「导入到 LiveContainer」。有多个版本时，先点版本号选择。"),
                    .init("已安装的应用没有「分享 IPA」？", "只有安装记录时，需要先导入原始 IPA。")
                ], keywords: "导出IPA 分享应用 导出安装包"),
                .init("修改应用名称", [
                    "在「待安装」点开应用，点「App 名称」。",
                    "输入新名称，点「保存」。",
                    "点「签名并安装」。"
                ], keywords: "改名 重命名"),
                .init("更换应用图标", [
                    "在「待安装」点开应用，点「App 图标」。",
                    "点「从照片选择」或「从文件选择」，选一张图片。",
                    "点「签名并安装」。"
                ], keywords: "换图标 修改图标"),
                .init("应用多开", [
                    "打开「应用」，点右上角「＋」→「从文件导入」，选中应用的 IPA。",
                    "提示「该版本已安装」时，选「作为新应用导入」。如果出现覆盖更新或降级提示，点「多开」。",
                    "在「待安装」点开应用，先选签名方式，再点「Bundle ID」。",
                    "Apple ID 签名不能加表情，可在末尾加 .copy。\n付费证书签名可以加表情。已装 App Store 版却装不上副本时，试试在原 ID 末尾加 🎉，例如 com.example.app🎉。",
                    "点「保存」，把「App 名称」改成容易区分的名字，再点「签名并安装」。"
                ], answers: [
                    .init("Bundle ID 改不了？", "重新导入原始 IPA，选「作为新应用导入」或「多开」，再修改。"),
                    .init("加了表情还是装不上？", "把表情换成 .copy2 再试。请确认付费证书的描述文件允许新的 Bundle ID。"),
                    .init("还想再装一份？", "每个副本都要用不同的 Bundle ID。免费签名时，每个副本都占一个安装名额。")
                ], keywords: "双开 分身 克隆 商店版 已有商店版 无法安装 表情包 emoji 包名冲突"),
                .init("添加或移除插件", [
                    "在「待安装」点开应用，点「插件」。",
                    "添加时，点「添加插件」或「添加」，选择插件文件。",
                    "移除时，点「选择」，勾选插件后点「移除」。",
                    "点「保存」，再点「签名并安装」。"
                ], keywords: "注入插件 删除插件 dylib deb"),
                .init("提取插件", [
                    "在「待安装」点开未签名的应用，点「插件」。",
                    "长按一个插件，点「提取」。批量提取时，点「选择」，勾选多个插件后点「提取」。",
                    "在分享菜单中点「存储到“文件”」，或分享到其他应用。"
                ], answers: [
                    .init("已安装的应用怎么提取？", "用付费证书签名的应用，如果还保留着原始 IPA，可在「已安装」点开应用，点「重新签名」→「插件」。提取后无需重新签名。")
                ], keywords: "导出插件 批量提取 保存插件 dylib framework bundle zip")
            ]),
            .init("续签与自动化", [
                .init("手动续签", answers: [
                    .init("只续签一个应用", "打开「应用」→「已安装」，点开应用，点「立即续签」。Seal 自身点「续签 Seal」。"),
                    .init("一次续签多个应用", "在「已安装」点「续签全部」。付费证书签的应用不参加。"),
                    .init("只有蜂窝网络", "先添加「Seal 自动续签」，选好回环 VPN。跳到快捷指令后，等它运行完。"),
                    .init("怎么知道成功了？", "点开应用，查看「有效期至」是否更新。")
                ], keywords: "单个 批量续签 全部续签"),
                shortcut,
                .init("每天自动续签", [
                    "先添加「Seal 自动续签」，手动运行成功一次。",
                    "打开「快捷指令」→「自动化」，新建自动化。",
                    "选「特定时间」，设好时间，选「每天」和「立即运行」。",
                    "点「下一步」，选择「Seal 自动续签」，确认保存。"
                ], keywords: "定时自动续签 自动化"),
                .init("设置到期提醒", [
                    "打开「我的」，开启「提前 24 小时提醒」。",
                    "允许通知，查看「下次提醒」时间。"
                ], keywords: "通知 过期")
            ]),
            .init("更多功能", [
                .init("添加软件源", [
                    "打开「源」，在软件源列表点右上角「＋」。",
                    "粘贴软件源地址，点「添加」。",
                    "点开刚添加的源，搜索应用。"
                ], answers: [
                    .init("提示需要访问密码？", "请向源维护者获取订阅直链，粘贴到「源地址」。"),
                    .init("怎么下载旧版本？", "如果源提供多个版本，点应用名下方的版本号，选好版本再下载。"),
                    .init("点「打开链接」后去哪找？", "网页下载不显示在 Seal 下载中心。下载好 IPA 后，在「文件」里找到它，点「分享」→「Seal」。"),
                    .init("下载后在哪里安装？", "下载完成后点「导入」，再到「应用」→「待安装」签名并安装。")
                ], keywords: "源地址 应用源 软件源密码 验证页 选择版本 切换版本"),
                .init("下载中心", [
                    "打开「源」，回到软件源列表，点右上角「＋」旁的下载图标。",
                    "下载完成后，点应用右侧的「导入」。",
                    "到「应用」→「待安装」签名并安装。"
                ], answers: [
                    .init("怎么暂停或继续？", "点下载进度圈暂停，点「继续」恢复。下载失败时点「重试」。"),
                    .init("怎么批量导入？", "点右上角「选择」，勾选已下载的应用，点「导入待安装」。"),
                    .init("怎么导出到 LiveContainer？", "点「选择」，勾选已下载的应用，点「导出 LiveContainer」。选了多个时，每导入一个就返回 Seal 继续。"),
                    .init("下载的插件怎么用？", "长按插件，点「添加到待签名应用」。要保存或分享，点插件右侧的「导出」。"),
                    .init("下载记录怎么不见了？", "IPA 导入成功后会移到「待安装」。超过 7 天的下载记录和文件也可能被清理。"),
                    .init("怎么删除下载？", "长按一项，点「移除下载记录」。这会取消下载或删除下载文件，不影响已导入或已安装的应用。")
                ], keywords: "下载管理 下载列表 暂停下载 继续下载 批量导入 删除下载 清理下载 下载记录"),
                .init("虚拟定位", [
                    "连接 Wi-Fi 和回环 VPN，打开「我的」→「虚拟定位」。",
                    "搜索地点或在地图上选点，点「开始模拟」。",
                    "测试结束后，点「恢复真实定位」。"
                ], answers: [.init("怎么模拟路线？", "设置起点和终点，或点「导入 GPX」。预览后点「开始路线模拟」，结束时点「结束并恢复定位」。")],
                keywords: "模拟定位 修改位置 路线"),
                jitGuide(phonePairing: phonePairing, tunnel: tunnel),
                .init("清理存储空间", [
                    "打开「我的」→「存储与清理」。",
                    "查看各项占用，点「一键清理」。"
                ], keywords: "存储与维护 缓存 垃圾")
            ]),
            .init("常见问题", [
                .init("Apple ID 需要验证", [
                    "打开「我的」→「Apple ID」，点开对应账号。",
                    "点「重新验证 Apple ID」，按提示完成验证。"
                ], keywords: "去验证 双重认证 验证码"),
                .init("已配对却连不上设备", [
                    "配对成功后，可用蜂窝数据签名和续签。",
                    "重新连接回环 VPN，回到应用页重试。",
                    "仅在设备页提示「需要重新配对」时重新配对。"
                ], keywords: "无法连接设备 配对失败 超时"),
                .init("卸载后还在「已安装」里", [
                    tunnel,
                    "在「我的」→「设备」确认「回环隧道」显示「已连接」。",
                    "回到「应用」→「已安装」，下拉刷新。"
                ], answers: [
                    .init("为什么没消失？", "没开回环时，Seal 可能无法确认应用已卸载，会暂时保留记录。"),
                    .init("刚装完就卸载了？", "等安装完成满 30 秒，再下拉刷新。"),
                    .init("刷新后还在？", "「从主屏幕移除」只会隐藏图标。若已选「删除 App」，请连上 Wi‑Fi，保持回环开启，再下拉刷新。"),
                    .init("怎么又出现在「待安装」？", "这里保留的是安装包。以后想重装可以直接用。")
                ], keywords: "桌面卸载 桌面删除 删除应用 删除后还在 已安装不消失 卸载不消失 卸载后还在 已安装列表没更新 没开回环 下拉刷新"),
                .init("签名或续签失败", answers: [
                    .init("提示 Bundle ID 冲突", "想保留商店版或多装一份，按「应用多开」修改 Bundle ID。要更新原应用就选覆盖安装。"),
                    .init("应用没有参加「续签全部」", "普通应用只有安装记录时，请先导入对应 IPA。付费证书签的应用请单独重新签名。"),
                    .init("付费证书已过期", "在「我的」→「签名证书」导入有效证书，再点开应用重新签名。")
                ], keywords: "签名失败 续签失败 包名冲突"),
                .init("没有弹出安装提示", [
                    "先回到主屏幕，看看应用是否正在安装。",
                    "如果没有，回到 Seal 查看安装进度。",
                    "若安装失败，换一个网络，再点「重试安装」。"
                ], keywords: "安装没有弹窗 安装失败 无法安装"),
                .init("快捷指令无法运行", answers: [
                    .init("找不到指令", "在使用指南里重新添加「Seal 自动续签」，保留原名。已有旧版时选「替换」。"),
                    .init("分享菜单里没有「快捷指令」", "选「存储到文件」，再到「文件」里打开保存的指令。"),
                    .init("没有自动连接 VPN", editShortcut + "确认「连接」和「断开」选了同一个回环 VPN，再解锁手机运行一次，并按提示授权。")
                ], keywords: "捷径 权限 未连接")
            ])
        ]
    }

    static func results(for query: String, in groups: [SigningGuideGroup]) -> [SigningGuideGroup] {
        SigningGuideSearchIndex(groups).results(for: query)
    }
}

/// Keep guide entries in their own sections, with the most relevant section first.
struct SigningGuideSearchIndex: Sendable {
    private typealias Field = PinyinSearchField

    private struct Article: Sendable {
        let original: SigningGuideArticle
        let title: Field
        let keywords: Field
        let abbreviations: Set<String>
        let body: [Field]

        init(_ article: SigningGuideArticle) {
            original = article
            title = Field(article.title)
            keywords = Field(article.keywords)
            abbreviations = Set(Field.words(keywords.text).compactMap { word in
                word.count >= 2 && word.allSatisfy { $0.isASCII && $0.isLetter } ? String(word) : nil
            })
            body = (article.steps + article.answers.flatMap { [$0.question, $0.text] }).map(Field.init)
        }

        func rank(_ term: Field.Query, sectionMatches: Bool) -> Int? {
            if !term.compact.isEmpty && (title.compact == term.compact || title.pinyin == term.compact
                || title.initials == term.compact) { return 0 }
            // Equally relevant titles retain the guide's original order, so a
            // how-to appears before troubleshooting for the same feature.
            if !term.compact.isEmpty, title.compact.contains(term.compact) { return 1 }
            // An explicit abbreviation such as LC outranks an incidental pinyin substring.
            if abbreviations.contains(term.compact) { return 2 }
            if term.matches(title) { return 3 }
            if term.matches(keywords) { return 4 }
            if sectionMatches { return 5 }
            return body.contains(where: term.matches) ? 6 : nil
        }
    }

    private struct Section: Sendable {
        let title: Field
        let articles: [Article]
    }

    private let original: [SigningGuideGroup]
    private let sections: [Section]

    init(_ groups: [SigningGuideGroup]) {
        original = groups
        // Keep one directory entry. A search can go straight to a specific tutorial.
        sections = groups.map { group in
            let searchable = group.articles.flatMap { [$0] + $0.topics }
            return Section(title: Field(group.title), articles: searchable.map(Article.init))
        }
    }

    func results(for query: String) -> [SigningGuideGroup] {
        let term = Field.Query(query)
        guard !term.raw.isEmpty else { return original }
        var groups: [(rank: Int, group: SigningGuideGroup)] = []
        for (group, section) in zip(original, sections) {
            let sectionMatches = term.matches(section.title)
            let hits = section.articles.compactMap { article -> (Int, SigningGuideArticle)? in
                guard let rank = article.rank(term, sectionMatches: sectionMatches) else { return nil }
                return (rank, article.original)
            }.sorted { $0.0 < $1.0 }
            guard let best = hits.first else { continue }
            groups.append((best.0, SigningGuideGroup(group.title, hits.map(\.1))))
        }
        return groups.sorted { $0.rank < $1.rank }.map(\.group)
    }
}

struct SigningAndRenewalGuideView: View {
    var isGuideActive: Bool = false
    var onGuideComplete: (() -> Void)? = nil
    var onGuideSkip: (() -> Void)? = nil

    // Completing the first-run step immediately changes the parent focus.
    // Keep the sheet's presenter mounted until the system share sheet closes.
    @State private var finishingImport = false
    @State private var query = ""
    @State private var showingShortcutImport = false
    @State private var searchIndex: SigningGuideSearchIndex?

    // Transliterate the whole catalog once, off the main thread. Opening the
    // guide and clearing the search both show the original list immediately.
    private static let preparedSearch: Task<SigningGuideSearchIndex, Never> = {
        let catalog = groups
        return Task.detached(priority: .utility) { SigningGuideSearchIndex(catalog) }
    }()

    private static let groups = SigningGuideCatalog.groups(
        phonePairing: PhonePairingPresentationPolicy(
            majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        ).usesPhonePairing,
        builtInTunnel: SealVPNRoutePolicy.supportsBuiltInTunnel
    )

    var body: some View {
        if isGuideActive || finishingImport {
            SigningGuideDetail(
                article: SigningGuideCatalog.shortcut,
                firstRun: true,
                onAdd: {
                    finishingImport = true
                    onGuideComplete?()
                },
                onDismiss: { finishingImport = false },
                onSkip: onGuideSkip
            )
        } else {
            directory
        }
    }

    private var directory: some View {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let groups = searching ? (searchIndex?.results(for: query) ?? []) : Self.groups
        return List {
            if !searching {
                Section {
                    GuideShortcutButton { showingShortcutImport = true }
                        .accessibilityIdentifier("guide-add-renewal-shortcut")
                }
            }
            ForEach(groups) { group in
                Section(group.title) {
                    ForEach(group.articles) { article in
                        NavigationLink {
                            SigningGuideDetail(article: article)
                        } label: {
                            Text(article.title)
                                .frame(minHeight: 28, alignment: .leading)
                        }
                    }
                    .listRowBackground(Color.sealSurface)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .sealScreenBackground(.secondary)
        .task {
            searchIndex = await Self.preparedSearch.value
        }
        .overlay {
            if searching && searchIndex == nil {
                ProgressView()
            } else if groups.isEmpty {
                Text("没找到相关内容，试试「配对」或「续签」。")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "搜索功能或常见问题")
        .navigationTitle("使用指南")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingShortcutImport) {
            AutomaticRenewalShortcutImportView()
        }
    }
}

private struct GuideShortcutButton: View {
    var firstRun = false
    let action: () -> Void

    var body: some View {
        Button(SigningGuideCatalog.addShortcutTitle, action: action)
            .sealPrimaryAction(cornerRadius: 14)
            .sealFirstRunHighlight(firstRun, step: .guide)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
    }
}

private struct SigningGuideDetail: View {
    let article: SigningGuideArticle
    var firstRun = false
    var onAdd: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    var onSkip: (() -> Void)? = nil
    @State private var addingShortcut = false
    @State private var sharingConfiguration: SigningGuideArticle.LoopbackConfiguration?

    var body: some View {
        List {
            if article.addsShortcut {
                Section {
                    GuideShortcutButton(firstRun: firstRun) {
                        addingShortcut = true
                        onAdd?()
                    }
                } header: {
                    if firstRun { Text("首次设置 · 最后一步") }
                }
            }
            if !article.steps.isEmpty {
                Section {
                    ForEach(article.steps.indices, id: \.self) { index in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text("\(index + 1)")
                                .font(.body.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Color.sealAccent)
                            Text(article.steps[index])
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 5)
                        .accessibilityElement(children: .combine)
                    }
                    .listRowBackground(Color.sealSurface)
                }
            }
            if !article.loopbackConfigurations.isEmpty {
                Section {
                    ForEach(article.loopbackConfigurations) { configuration in
                        Button {
                            sharingConfiguration = configuration
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(configuration.title)
                                        .font(.body.weight(.semibold))
                                    Text(configuration.subtitle + " · " + configuration.filename)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                    Text(configuration.note)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "square.and.arrow.up")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Color.sealAccent)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("guide-loopback-config-\(configuration.resourceName)")
                        .padding(.vertical, 4)
                    }
                    .listRowBackground(Color.sealSurface)
                } header: {
                    Text("配置文件")
                } footer: {
                    Text("点右侧按钮分享给对应的回环工具，或先存到“文件”再导入。")
                }
            }
            if !article.answers.isEmpty {
                Section {
                    ForEach(article.answers, id: \.question) { answer in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(answer.question).font(.headline)
                            Text(answer.text).foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 6)
                        .accessibilityElement(children: .combine)
                    }
                    .listRowBackground(Color.sealSurface)
                }
            }
            if !article.topics.isEmpty {
                Section("相关教程") {
                    ForEach(article.topics) { topic in
                        NavigationLink {
                            SigningGuideDetail(article: topic)
                        } label: {
                            Text(topic.title).frame(minHeight: 28, alignment: .leading)
                        }
                    }
                    .listRowBackground(Color.sealSurface)
                }
            }
            if firstRun {
                Button("跳过这一步") { onSkip?() }
                    .foregroundStyle(Color.sealAccent)
                    .listRowBackground(Color.sealSurface)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .sealScreenBackground(.secondary)
        .navigationTitle(article.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $addingShortcut, onDismiss: onDismiss) {
            AutomaticRenewalShortcutImportView()
        }
        .sheet(item: $sharingConfiguration) { configuration in
            LoopbackConfigurationShareView(configuration: configuration)
        }
    }
}

private struct LoopbackConfigurationShareView: View {
    let configuration: SigningGuideArticle.LoopbackConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var fileURL: URL?
    @State private var failure: String?

    var body: some View {
        Group {
            if let fileURL {
                ShareSheet(activityItems: [fileURL])
                    .ignoresSafeArea()
            } else if let failure {
                VStack(spacing: 16) {
                    Text("无法准备配置文件")
                        .font(.headline)
                    Text(failure)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("关闭") { dismiss() }
                        .sealPrimaryAction(cornerRadius: 14)
                }
                .padding(24)
            } else {
                ProgressView("准备配置文件…")
            }
        }
        .task {
            guard fileURL == nil, failure == nil else { return }
            guard let url = configuration.bundledURL() else {
                failure = "请更新 Seal 后重新打开使用指南。"
                return
            }
            fileURL = url
        }
    }
}
