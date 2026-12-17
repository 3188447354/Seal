import Foundation
import Testing
@testable import Seal

struct SigningGuideCatalogTests {
    @Test(arguments: [true, false], [true, false])
    func jitGuideUsesTheInstalledAppAndAvailableConnection(phone: Bool, builtIn: Bool) throws {
        let groups = SigningGuideCatalog.groups(phonePairing: phone, builtInTunnel: builtIn)
        let directory = groups.flatMap(\.articles)
        let article = try #require(directory.first { $0.title == "启用 JIT" })
        let tunnel = try #require(directory.first { $0.title == "连接回环 VPN" })
        #expect(article.steps.contains { $0.contains("已配对") })
        let connection = try #require(tunnel.steps.first)
        #expect(article.steps.contains(connection))
        #expect(article.steps.contains { $0.contains("「应用」→「已安装」") })
        #expect(article.steps.last?.contains("闪电") == true)
        #expect(article.answers.contains { $0.text.contains("重新启用") })
        #expect(article.topics.allSatisfy { !$0.addsShortcut && $0.topics.isEmpty })
        let content = ([article] + article.topics).flatMap { $0.steps + $0.answers.map(\.text) }.joined()
        #expect(!content.contains("+ → 启用 JIT") && !content.contains("「＋」→「启用 JIT」"))
        #expect(content.contains("开始设备配对") == phone)
        #expect(content.contains("导入配对文件") == !phone)
        #expect(content.contains("仅绑定 UDID") && content.contains("允许调试应用"))
        #expect(content.contains("远程配对") && content.contains("开发者模式"))
    }

    @Test
    func jitTutorialsAreSearchableWithoutClutteringTheDirectory() throws {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: false)
        let index = SigningGuideSearchIndex(groups)
        let directory = groups.flatMap(\.articles)
        let article = try #require(directory.first { $0.title == "启用 JIT" })
        #expect(index.results(for: "").flatMap(\.articles).map(\.id) == directory.map(\.id))
        for term in ["jit", "开启JIT", "JIT怎么用", "即时编译"] {
            #expect(index.results(for: term).first?.articles.first?.id == article.id, "query \(term)")
        }
        let allIDs = directory.flatMap { [$0.id] + $0.topics.map(\.id) }
        #expect(Set(allIDs).count == allIDs.count)
        #expect(article.topics.count == 4)
        for (title, queries, controls) in [
            ("看不到闪电或 JIT 启用失败", ["没有闪电", "meiyoushandian", "JIT失败", "设备响应超时", "E96"], ["下拉刷新", "查看全部权限", "回环隧道"]),
            ("导入和切换 JIT 脚本", ["JIT 脚本", "管理脚本", "daorujiaoben"], ["长按", "管理脚本", ".js", "「使用」", "自动选择"]),
            ("用快捷指令启用 JIT", ["JIT快捷指令", "JIT捷径"], ["快捷指令", "启用 JIT", "选择目标应用", "回环 VPN"]),
            ("在 LiveContainer 中使用 JIT", ["LiveContainer", "LC", "Launch with JIT", "JIT Launch Script"], ["StikDebug", "Launch with JIT", "手动切回"])
        ] {
            let topic = try #require(article.topics.first { $0.title == title })
            let content = (topic.steps + topic.answers.map(\.text)).joined()
            for control in controls { #expect(content.contains(control), "Missing \(control) in \(title)") }
            for term in queries {
                #expect(index.results(for: term).first?.articles.first?.id == topic.id, "query \(term)")
            }
        }
    }

    @Test(arguments: [true, false], [true, false])
    func showsOnlyRelevantInstructions(phone: Bool, builtIn: Bool) throws {
        let groups = SigningGuideCatalog.groups(phonePairing: phone, builtInTunnel: builtIn)
        let articles = groups.flatMap(\.articles).flatMap { [$0] + $0.topics }
        #expect(Set(groups.map(\.id)).count == groups.count)
        #expect(Set(articles.map(\.id)).count == articles.count)
        #expect(articles.filter(\.addsShortcut).map(\.id) == [SigningGuideCatalog.shortcut.id])
        for article in articles {
            #expect(!article.steps.isEmpty || !article.answers.isEmpty)
            #expect(Set(article.answers.map(\.question)).count == article.answers.count)
        }
        let pairing = try #require(articles.first { $0.title == "设备配对" })
        #expect(pairing.steps.contains(PairingActivityAttributes.developerModePairingInstruction) == phone)
        #expect((pairing.steps == SealPairingGuide.computerSteps) == !phone)
        let tunnel = try #require(articles.first { $0.title == "连接回环 VPN" })
        #expect(tunnel.steps.contains { $0.contains("内置回环") } == builtIn)
    }

    @Test(arguments: [true, false], [true, false])
    func uninstallHelpUsesAvailableTunnelAndExplainsRefresh(phone: Bool, builtIn: Bool) throws {
        let groups = SigningGuideCatalog.groups(phonePairing: phone, builtInTunnel: builtIn)
        let index = SigningGuideSearchIndex(groups)
        let faq = try #require(groups.first { $0.title == "常见问题" })
        let article = try #require(faq.articles.first { $0.title.contains("卸载") })
        #expect(article.steps.first?.contains("内置回环") == builtIn)
        #expect(article.steps.last?.contains("下拉刷新") == true)
        #expect(article.answers.contains { $0.text.contains("从主屏幕移除") })
        #expect(article.answers.contains { $0.text.contains("30 秒") })
        for query in ["卸载", "桌面卸载", "没开回环", "已安装不消失", "下拉刷新", "xiezai", "zhuomianxiezai"] {
            #expect(index.results(for: query).first?.articles.first?.id == article.id, "query \(query)")
        }
    }

    @Test(arguments: [true, false], [true, false])
    func certificateGuideWithoutPairing(phone: Bool, builtIn: Bool) throws {
        let groups = SigningGuideCatalog.groups(phonePairing: phone, builtInTunnel: builtIn)
        let index = SigningGuideSearchIndex(groups)
        for keyword in ["绑定设备", "免配对", "没电脑", "没配对文件", "UDID", "bangdingshebei"] {
            let guide = try #require(index.results(for: keyword).flatMap(\.articles).first { $0.title == "免配对用证书签名" })
            let steps = guide.steps.joined()
            #expect(steps.contains("已下载描述文件"))
            #expect(steps.contains("签名并安装"))
            #expect(!steps.contains("卡密"))
            #expect(!steps.contains("购买"))
        }
    }

    @Test
    func shortcutSetupStaysInShortcutsAfterAdding() {
        let steps = SigningGuideCatalog.shortcut.steps
        #expect(steps.first?.contains(SigningGuideCatalog.addShortcutTitle) == true)
        #expect(steps.first?.contains("分享菜单") == true)
        #expect(steps.contains { $0.contains("所有快捷指令") && $0.contains("卡片上的「…」") })
        #expect(steps.contains { $0.contains("连接") && $0.contains("断开") && $0.contains("同一个回环 VPN") })
        #expect(steps.last?.contains("允许访问「设置」") == true)
        #expect(!steps.contains { $0.contains("回到本页") || $0.contains("编辑指令") })
    }

    @Test
    func certificateInstructionsDistinguishDeveloperKeysFromPaidBackups() throws {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: false)
        let certificates = try #require(groups.first { $0.title == "签名证书" })
        let index = SigningGuideSearchIndex(groups)
        for (query, action, file) in [
            ("导出开发证书", "导出证书", "P12"), ("导入开发证书", "导入开发证书", "P12"),
            ("导入付费证书", "选择证书 ZIP", "描述文件"), ("导出付费证书", "备份证书与描述文件", "ZIP")
        ] {
            let result = try #require(index.results(for: query).first?.articles.first)
            #expect(certificates.articles.contains { $0.id == result.id })
            let steps = result.steps.joined()
            #expect(steps.contains(action) && steps.contains(file), "query \(query)")
            if file == "P12" {
                #expect(steps.contains("序列号") && steps.contains("本机私钥"))
            }
        }
    }

    @Test
    func certificatePermissionsDescribeBothMenusAndProfileSelection() throws {
        let groups = SigningGuideCatalog.groups(phonePairing: false, builtInTunnel: false)
        let section = try #require(groups.first { $0.title == "签名证书" })
        let article = try #require(section.articles.first { $0.title == "查看 Apple ID 和证书权限" })
        let steps = article.steps.joined()
        for item in ["「我的」", "「签名证书」", "「Apple ID」", "展开", "「付费证书」", "「…」→「查看全部权限」", "描述文件", "Bundle ID"] {
            #expect(steps.contains(item), "Missing step \(item)")
        }
        let answers = article.answers.map(\.text).joined()
        #expect(answers.contains("通过 App Groups 共享数据") && answers.contains("允许调试应用"))
        let index = SigningGuideSearchIndex(groups)
        for term in ["ID权限", "Apple ID 权限", "付费证书权限", "查看全部权限", "zhengshuquanxian", "AppGroup", "get-task-allow"] {
            #expect(index.results(for: term).first?.articles.first?.id == article.id, "query \(term)")
        }
    }

    @Test
    func paidCertificateBundleIDGuideExplainsSelectionAndRestore() throws {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: false)
        let group = try #require(groups.first { $0.title == "签名与安装" })
        let article = try #require(group.articles.first { $0.title == "使用证书的 Bundle ID 签名" })
        #expect(article.steps.first?.contains("保留应用原来的 Bundle ID") == true)
        let steps = article.steps.joined()
        for label in ["「待安装」", "付费证书", "「Bundle ID」", "「使用证书的 Bundle ID 签名」", "「选择证书的 Bundle ID」", "「保存」", "「签名并安装」"] {
            #expect(steps.contains(label), "Missing \(label)")
        }
        let answers = article.answers.map(\.text).joined()
        for item in ["Apple ID 自签", "通配符", "使用阅读的 Bundle ID 签名", "无法覆盖原应用", "自动匹配", "确认并签名", "「App Group」"] {
            #expect(answers.contains(item), "Missing \(item)")
        }
        let index = SigningGuideSearchIndex(groups)
        for term in ["Bundle ID", "使用证书BundleID", "证书包名", "zhengshubaoming", "恢复原包名", "请修改 Bundle ID 或更换证书", "缺少AppGroup", "手动选组"] {
            #expect(index.results(for: term).first?.articles.first?.id == article.id, "query \(term)")
        }
    }

    @Test
    func storeCopyInstructionsKeepEmojiSpecificToPaidSigning() throws {
        let groups = SigningGuideCatalog.groups(phonePairing: false, builtInTunnel: true)
        let index = SigningGuideSearchIndex(groups)
        let article = try #require(groups.flatMap(\.articles).first { $0.title == "应用多开" })
        for query in ["商店版", "表情包", "emoji", "biaoqingbao"] {
            #expect(index.results(for: query).first?.articles.first?.id == article.id)
        }
        let steps = article.steps.joined()
        #expect(steps.contains("Apple ID 签名不能加表情") && steps.contains(".copy"))
        #expect(steps.contains("付费证书签名可以加表情") && steps.contains("App Store"))
        #expect(steps.contains("com.example.app🎉") && steps.contains("签名并安装"))
        #expect(article.answers.contains { $0.text.contains(".copy2") && $0.text.contains("描述文件") })
    }

    @Test
    func findsDownloadCenterByNameAndCommonActions() throws {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: false)
        let index = SigningGuideSearchIndex(groups)
        let section = try #require(groups.first { $0.title == "更多功能" })
        let article = try #require(section.articles.first { $0.title == "下载中心" })
        let source = try #require(section.articles.first { $0.title == "添加软件源" })
        #expect(index.results(for: "打开链接").flatMap(\.articles).contains { $0.id == source.id })
        #expect(source.answers.contains { $0.text.contains("网页下载不显示在 Seal 下载中心") })
        for query in ["下载中心", "xiazaizhongxin", "xzzx", "暂停下载", "批量导入", "下载记录", "删除下载"] {
            #expect(index.results(for: query).first?.articles.first?.id == article.id, "query \(query)")
        }
        for query in ["导入待安装", "导出 LiveContainer", "添加到待签名应用", "移除下载记录"] {
            #expect(index.results(for: query).flatMap(\.articles).contains { $0.id == article.id })
        }
    }

    @Test
    func findsTitlesAnswersAndCommonSearchNames() {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: true)
        func titles(_ query: String) -> [String] {
            SigningGuideCatalog.results(for: query, in: groups).flatMap(\.articles).map(\.title)
        }
        #expect(titles("  ") == groups.flatMap(\.articles).map(\.title))
        #expect(titles(" 双开 ") == ["应用多开"])
        #expect(titles("改名").contains("修改应用名称"))
        #expect(titles("vpn").contains(SigningGuideCatalog.shortcut.title))
        #expect(titles("小组件").contains("免费 Apple ID 能装几个？"))
        #expect(titles("udid").contains("付费证书能装几个？"))
        #expect(titles("分享 IPA").first == "分享 IPA")
        #expect(titles("补导IPA").first == "导入 IPA")
        #expect(titles("验证页").first == "添加软件源")
        #expect(titles("选择版本").first == "添加软件源")
        #expect(titles("没有这篇教程").isEmpty)
    }

    @Test(arguments: [true, false], [true, false])
    func pinyinSearchFindsRelevantTitlesFirst(phone: Bool, builtIn: Bool) {
        let groups = SigningGuideCatalog.groups(phonePairing: phone, builtInTunnel: builtIn)
        let index = SigningGuideSearchIndex(groups)
        func first(_ query: String) -> String? {
            index.results(for: query).first?.articles.first?.title
        }
        for query in ["peidui", "shebeipeidui", "SBPD", "shè bèi pèi duì", "设备peidui", "shebei配对", "shebeipei", "ＳＢＰＤ"] {
            #expect(first(query) == "设备配对", "query \(query)")
        }
        #expect(first("kuaijiezhiling") == "添加快捷指令")
        #expect(first("kjzl") == "添加快捷指令")
        #expect(first("kjzlwf yx") == "快捷指令无法运行")
        #expect(first("zidongxuqian") == "每天自动续签")
        #expect(first("tjzdxqkjzl") == "添加快捷指令")
        #expect(first("xndw") == "虚拟定位")
        #expect(first("daoru IPA") == "导入 IPA")
        #expect(first("drqmzs") == "导入付费证书")
        #expect(first("meitian zidong xuqian") == "每天自动续签")
        #expect(first("lianjiehuihuanvpn") == "连接回环 VPN")
        #expect(first("yingyongduokai") == "应用多开")
        #expect(first("qiyongjit") == "启用 JIT")
        #expect(first("ruanjianyuan") == "添加软件源")
        #expect(first("bucunzaiabc") == nil)
    }

    @Test
    func searchesSectionLabelsAliasesStepsQuestionsAndAnswers() {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: true)
        let index = SigningGuideSearchIndex(groups)
        func titles(_ q: String) -> [String] {
            index.results(for: q).flatMap(\.articles).map(\.title)
        }
        #expect(titles("  ") == groups.flatMap(\.articles).map(\.title))
        #expect(titles("shuang kai").contains("应用多开"))
        #expect(titles("kaifazhemoshi").contains("设备配对"))
        #expect(titles("yinsiyuanquan").contains("设备配对"))
        #expect(titles("meiyouzidonglianjievpn").contains("快捷指令无法运行"))
        #expect(titles("xiaozujian").contains("免费 Apple ID 能装几个？"))
        #expect(titles("cun chu yu wei hu").contains("清理存储空间"))
        #expect(titles("常见问题") == titles("changjianwenti"))
        #expect(!titles("changjianwenti").isEmpty)
        #expect(titles("cjwt") == titles("常见问题"))
        #expect(titles("wifi").contains("设备配对"))
        #expect(titles("ditu").contains("虚拟定位"))
    }
}
