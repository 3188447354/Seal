import SwiftUI

/// Seal 用户协议。条款以 Seal 当前的个人 IPA 签名与续签功能为边界。
struct UserAgreementView: View {
    var handwriting: AgreementHandwritingView? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("生效日期：\(AgreementMetadata.Terms.effectiveDate)")
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
                    .padding(.top, 4)

                policySection(
                    title: "引言",
                    body: """
                    Seal 由 MJorb 开发，面向个人开发者和测试人员，用于 iOS 应用的开发、真机调试和经授权的测试。使用 Seal 前，请阅读本协议及《隐私政策》，尤其留意账号与证书使用、虚拟定位、付费服务、数据管理和责任条款。对条款有疑问，可通过文末邮箱联系我们。
                    """
                )

                policySection(
                    title: "一、测试用途与授权范围",
                    body: """
                    请在自己拥有或获准管理的设备上，处理自己开发或获准测试的应用，并使用自己合法持有或获准使用的 Apple 账号、签名证书、描述文件和配对资料。测试授权的范围以权利人的许可为准。涉及 Apple 账号、开发者服务、设备注册、证书和应用分发时，适用 Apple 的相关规则。

                    请仅在获得相应授权的范围内复制、修改、导出或交付测试包。未经权利人许可，请勿公开分发或销售第三方应用，也请勿利用 Seal 传播恶意软件、窃取数据、冒用身份或侵害他人合法权益。

                    Seal 独立开发。Apple、iOS、App Store 和第三方应用的名称与标识归各自权利人。Apple 及第三方服务由各自提供方提供。
                    """
                )

                policySection(
                    title: "二、签名、安装与真机调试",
                    body: """
                    IPA 导入、签名、安装、更新和续签用于准备和维护测试应用。您可使用 Apple ID 或已获授权的证书和描述文件。请根据界面确认待处理的应用、Bundle ID、签名身份及安装设备。覆盖安装、更换签名身份或移除应用前，请先备份需要保留的数据。

                    设备配对、本地网络和设备隧道用于连接获授权的测试设备。请妥善保管账号密码、验证码、签名私钥和配对文件。在系统允许时，JIT 可用于您有权调试的应用。已安装应用的扫描和记录恢复取决于系统可读范围，部分图标、到期时间或签名记录可能无法补回。

                    快捷指令可按您设置的条件执行签名或续签。请核对要运行的任务及目标应用，可在「快捷指令」中暂停或删除自动化。桌面小组件用于查看所选应用的签名到期记录，也可设置显示内容和背景。
                    """
                )

                policySection(
                    title: "三、虚拟定位测试",
                    body: """
                    虚拟定位供开发者和测试人员核对应用在不同位置或移动路线上的表现，例如检查附近功能、导航提示和到达事件。支持单点模拟、路线模拟，也可以从 GPX 文件导入测试路线。请仅用于获授权的应用、设备和测试场景。

                    最低支持 iOS 17.4。iOS 17.4 至 iOS 26.x 请按使用指南通过电脑配对，iOS 27 及以上可在手机上发起配对。开始模拟前须完成配对并连通设备服务。实际可用性取决于系统版本和设备连接状态。

                    模拟期间，设备上使用系统定位的其他应用可能读到模拟位置。测试结束后，请点「恢复真实定位」或「结束路线并恢复」，并核对是否恢复。请遵守所测试应用的规则，禁止用模拟位置伪造考勤、行程或交易记录，骗取权益，妨碍安全服务或侵害他人权益。
                    """
                )

                policySection(
                    title: "四、软件源、下载与导出",
                    body: """
                    软件源用于查找和取得获授权的测试安装包或插件。访问权限、设备授权和卡密兑换由相应源提供方管理。下载或安装前请核对来源、版本和使用许可。第三方源的内容、交易和售后由相应提供方管理。

                    下载中心用于管理下载任务、删除本地下载和将测试包导入待安装。选择分享到本地文件夹、其他应用或导出到 LiveContainer 时，请确认接收方和交付内容，并遵守相关服务条款。导出前请确认自己拥有交付文件或链接所需的授权。
                    """
                )

                policySection(
                    title: "五、付费服务与赞赏",
                    body: """
                    Seal 的基础签名和续签功能免费提供。官方源套餐是可选服务。下单前请核对购买页列明的价格、期限、适用设备及服务内容。付款和卡密兑换以服务端确认的结果为准。费用对应所选服务，资源版权及使用许可仍由相应权利人决定。

                    遇到重复付款、未到账、兑换异常或退款争议，可提供订单号通过文末邮箱联系核查。售后和退款按适用法律及实际交易处理。

                    赞赏为自愿支持。是否提供联系资料、是否加入公开支持名单，均由您分别决定。处理方式及撤下公开资料的渠道见《隐私政策》。
                    """
                )

                policySection(
                    title: "六、版本更新与功能可用性",
                    body: """
                    Seal 可在应用内发布公告和版本更新说明。请从应用提供的更新入口核对版本并选择下载。iOS、Apple 或第三方服务变化，及证书到期、吊销、系统信任变化或设备离线，均可能影响签名、安装、续签、定位模拟或后台任务。请在测试前核对运行条件。
                    """
                )

                policySection(
                    title: "七、隐私、数据与凭据安全",
                    body: """
                    账号、设备、测试包、定位和交易资料的处理方式，以及管理权限、删除记录和行使隐私权利的渠道，见《隐私政策》。清理 Seal 的本机记录、卸载测试应用和删除服务端订单属于不同操作，请核对界面提示。

                    导出的 .p12 含签名私钥，当前导出密码为“1”。请仅向可信接收方交付并妥善保存。导出诊断日志时，请检查其中的设备、账号或链接信息，并按排查需要选择接收方。
                    """
                )

                policySection(
                    title: "八、知识产权与开源许可",
                    body: "Seal 的软件代码、界面、图标和文案的权利归相应权利人。开源组件按各自许可证提供，许可内容可在应用内「开源许可」查看。您导入的应用、插件和文件依其权利人的许可使用。"
                )

                policySection(
                    title: "九、责任、终止与争议处理",
                    body: """
                    您应对自己选用的账号、证书、设备、测试包及操作承担相应责任。开发者依适用法律承担其应承担的责任，用户依法享有的消费者权益及其他法定权利继续适用。

                    您可随时停止使用 Seal。协议发生实质变化时，我们会在应用内提示，必要时请您重新确认。协议的订立、效力和履行适用中华人民共和国法律，强制性适用法律另有规定的，从其规定。发生争议时，可先通过下方渠道联系处理，也可依法向有管辖权的人民法院提起诉讼。
                    """
                )

                policySection(
                    title: "十、联系我们",
                    body: "开发者为 MJorb。使用、账单、安全及隐私问题请联系 mjorb@foxmail.com。请避免发送账号密码、验证码或签名私钥。"
                )
                if let handwriting {
                    handwriting
                } else {
                    AgreementSavedHandwriting()
                }
            }
            .padding(20)
        }
        .navigationTitle(AgreementMetadata.Terms.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { agreementToolbar(title: AgreementMetadata.Terms.title, effectiveDate: AgreementMetadata.Terms.effectiveDate) }
        .sealScreenBackground()
    }

    private func policySection(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.body.weight(.semibold))
            Text(body).font(.subheadline).foregroundStyle(Color.sealTextSecondary).lineSpacing(4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .sealContentCard(.compact)
    }

    @ToolbarContentBuilder
    private func agreementToolbar(title: String, effectiveDate: String) -> some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 2) {
                Text(title).font(.headline)
                Text("v\(AgreementVersion.current) · \(effectiveDate) 生效")
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
            }
        }
    }
}
