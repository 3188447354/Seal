import SwiftUI

/// Seal 隐私政策。内容与当前功能、权限和外部通信保持一致。
struct PrivacyNoticeView: View {
    var confirmation: AgreementPrivacyConfirmation? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("生效日期：\(AgreementMetadata.Privacy.effectiveDate)")
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
                    .padding(.top, 4)

                policySection(
                    title: "引言与适用范围",
                    body: """
                    Seal 由 MJorb 开发，面向个人开发者和测试人员。本政策说明 Seal 在提供经授权的应用测试功能时如何处理信息，以及您如何管理权限和行使权利。您访问的 Apple 服务、第三方软件源、支付渠道或外部应用会按各自规则处理其取得的信息。开发者的联系邮箱为 mjorb@foxmail.com。
                    """
                )

                policySection(
                    title: "一、处理的信息与用途",
                    body: """
                    Apple ID、登录验证信息和会话令牌用于连接 Apple 服务。证书、私钥和描述文件用于签名和续签。Seal 通过系统钥匙串及由钥匙串密钥保护的本机恢复文件保存相关凭据。使用快捷指令时，相关任务会按您选定的应用和条件使用本机已有资料。

                    设备名称、型号、系统版本、UDID 和配对材料用于设备配对、设备服务连接、安装及续签。Seal 读取系统允许访问的已安装应用资料，用于识别测试应用和恢复记录。资料可包括应用名称、图标、版本、Bundle ID、签名和描述文件信息。

                    您主动选择「绑定设备」并在系统设置中确认后，iOS 会向 Seal 发送本机 UDID 和带签名的验证信息。绑定请求 10 分钟内有效，服务器收到领取确认后删除绑定记录，超时记录在后续请求时清理。Seal 将绑定结果保存在本机钥匙串，用于显示设备信息、确认购买资格及应用集授权。应用集使用 UDID 的摘要匹配本机授权缓存。免配对绑定取得的 UDID 不用于分析，也不会随第三方软件源请求发送。

                    您选择的测试包、插件、导入链接、软件源地址、应用资料和下载进度用于搜索、导入、下载、安装和导出。下载任务可通过系统后台传输执行。文件、图标和目录缓存保存在本机。

                    小组件在本机读取您选择的应用、显示名称、签名到期信息和背景。自选图片由系统照片选择器交付，并为小组件在本机保存。通知和实时活动用于到期提醒、续签结果及配对提示。

                    使用官方源付费服务时，处理订单号、套餐、金额、支付方式、支付状态、设备授权及卡密兑换结果。自愿提供的赞赏资料按下文说明处理。诊断日志用于排查问题，可能包含时间、操作、错误码及相关账号、设备或链接信息。日志在本机滚动保存，默认保留最近 10,000 条，由您决定是否导出或分享。
                    """
                )

                policySection(
                    title: "二、权限与系统能力",
                    body: """
                    本地网络和设备隧道用于发现、配对和连接测试设备，以及交付安装所需数据。经系统授权时，Seal 可使用内置 VPN 访问设备服务。选择将本地测试包导出到 LiveContainer 时，Seal 可经设备本机回环地址临时交付该文件。

                    使用虚拟定位时，Seal 会请求系统定位权限。精确位置可能反映真实行踪，用于显示当前位置、比对模拟坐标和确认恢复结果。您选择的坐标、路线或从 GPX 文件导入的轨迹用于向已配对设备发送模拟位置。模拟期间切到后台时，Seal 可能继续接收定位更新以核对结果，系统会显示定位提示。关闭定位权限可能影响当前位置显示和恢复核验。

                    定位收藏和最近记录保存在本机，可在虚拟定位页删除。您查询地点、查找选点地址或规划路线时，Seal 会将完成该操作所需的查询内容、选定坐标或路线端点交给 Apple 地图服务。您可在 iOS 设置中管理 Seal 的定位权限。

                    文件和照片由您通过系统选择器选择。保存赞赏码等图片时使用系统相册添加权限。粘贴链接或卡密时，Seal 处理您交付的文本。

                    您可在 iOS 设置中管理定位、本地网络、通知或 VPN 配置，也可关闭快捷指令自动化或移除小组件。拒绝或关闭权限会影响依赖该权限的功能，您仍可使用所需条件已满足的其他功能。

                    《用户协议》的手写笔迹在本机识别并保存。《隐私政策》的阅读确认与对应版本也保存在本机，用于在协议页显示确认记录。
                    """
                )

                policySection(
                    title: "三、信息的对外传输",
                    body: """
                    使用 Apple ID 登录、注册设备、申请证书和描述文件时，向 Apple 发送认证、设备和应用注册所需的信息。所配置的第三方 Anisette 服务可能收到认证准备所需的环境标识和请求数据，具体处理适用其规则。

                    刷新软件源或获取文件时，提供方可能收到 IP 地址、客户端信息、访问链接及其参数。Seal 已取得配对 UDID 时，读取官方源或所添加第三方源的目录可能携带 UDID，用于识别设备及核验授权。请求可能通过表单或链接参数发送。主动导出文件或打开外部链接时，所选接收方可取得相应文件或链接。

                    官方源核验设备授权时处理 UDID、卡密及相关记录。订单支付由购买页所示网关及所选支付渠道处理，订单状态由服务端核验。Seal 处理订单与支付结果，支付凭据由相应支付渠道处理。

                    赞赏后，您可自愿提供用来联系或确认身份的 QQ 号或微信号。如您同意公开展示，可在支持名单显示约定的昵称、头像和赞赏信息。绑定 QQ 头像时，服务端会从腾讯请求相应头像并更新。您可通过下方邮箱要求修改或移除展示。

                    只有您主动开启「\(SealUsageConsent.title)」后，Seal 才会在每天首次打开时向开发者发送使用日期、Seal 版本、系统主版本、Seal 的签名方式以及本机随机生成的安装标识，用于去重、统计活跃情况和版本分布，帮助改进兼容性。分析数据不包括 Apple ID、密码、设备 UDID、签名证书、私钥、个人文件、应用列表或诊断日志。

                    版本更新、公告和支持名单等网络请求会访问相应服务，相关服务可收到完成请求所需的版本或连接信息。已安装清单、诊断日志和自选小组件图片用于本机功能，主动导出时由您决定接收方。Seal 不将这些信息用于广告追踪，也不出售个人信息。
                    """
                )

                policySection(
                    title: "四、本地存储、保留与删除",
                    body: """
                    本机账号与配对资料、下载文件、应用记录、小组件图片、订单记录和日志会为对应功能保留。您可在对应页面删除或清理。移除源不会自动移除已导入的测试包；卸载 Seal 后，外部导出文件、服务端记录和系统可能继续保留的钥匙串数据需要分别管理。

                    您可以随时在「我的」→「关于 Seal」的「分析与改进」中关闭「\(SealUsageConsent.title)」。拒绝或关闭不影响其他功能。关闭后停止发送，本机保留随机标识及最后一次成功记录以避免重复计数。服务器仅保存标识摘要和统计明细，明细最多保留 180 天，之后只留汇总数字。可通过下方邮箱联系开发者处理删除请求。

                    官方源订单与设备授权资料用于交付授权、核对交易和处理售后。原则上只在实现这些目的所需期间内保留，法律要求另行保留的按规定执行。对于您提供的赞赏记录和公开展示资料，可通过下方邮箱申请查询、更正、删除或撤下展示。
                    """
                )

                policySection(
                    title: "五、安全措施与风险提示",
                    body: """
                    Seal 使用系统钥匙串和本机加密恢复文件保护凭据。访问 Apple 及 Seal 官方网络服务使用相应的加密连接。添加第三方源前，请核对服务提供方和链接，避免公开带授权参数的地址。

                    导出的 .p12 含签名私钥，请分开保管证书文件和导出密码。请妥善保管账号验证码、设备配对文件、卡密和诊断日志。
                    """
                )

                policySection(
                    title: "六、您的选择与权利",
                    body: """
                    您可管理账号、设备配对、软件源、下载、小组件背景及日志，也可选择是否使用付费服务、外部导出与赞赏展示。您可通过下方邮箱申请查阅、复制、更正或删除由我们处理的个人信息，撤回可选功能的同意，或要求说明处理规则。

                    请提供便于核对请求的信息，例如订单号或相关展示记录。请勿发送 Apple ID 密码、验证码或签名私钥。
                    """
                )

                policySection(
                    title: "七、未成年人",
                    body: "未成年人应在监护人同意和指导下使用 Seal。处理不满十四周岁未成年人的个人信息前，应由其父母或其他监护人同意。监护人可通过文末邮箱联系我们，申请查阅、更正或删除相关信息。"
                )

                policySection(
                    title: "八、政策更新与联系我们",
                    body: "功能、权限、外部服务或适用规则发生实质变化时，我们会更新本政策并在应用内提示。涉及个人信息处理目的、方式或范围的重大变化，将在继续处理前请您重新确认。\n\n开发者：MJorb\n联系渠道：mjorb@foxmail.com"
                )

                Text("本隐私政策是《Seal 用户协议》的组成部分。")
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
                    .padding(.top, 8)

                if let confirmation {
                    confirmation
                } else {
                    AgreementSavedPrivacyConfirmation()
                }
            }
            .padding(20)
        }
        .navigationTitle(AgreementMetadata.Privacy.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { agreementToolbar(title: AgreementMetadata.Privacy.title, effectiveDate: AgreementMetadata.Privacy.effectiveDate) }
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
                Text("v\(AgreementMetadata.Privacy.displayVersion) · \(effectiveDate) 生效")
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .singleLine()
            }
        }
    }
}
