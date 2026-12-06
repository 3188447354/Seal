import SwiftUI
import UIKit



struct SealCommunityView: View {
    @Environment(\.openURL) private var openURL

    // ⚠️ **这两行必须指向同一个群** ✗ —— 它们是**两条路径**，不是「链接 + 备份」✓：
    //   · `qqGroupNumber` → `mqqapi://card/show_pslcard?...&uin=<群号>&card_type=group`
    //     （**主路径**：QQ 装了就直接打开群资料卡 ✓）
    //   · `qqJoinURL` → 只在 **QQ 没装**、scheme 打不开时兜底 ✓
    // ⇒ 2026-09-20 换群时踩到：短链换了新群、群号还留着旧的 ⇒ **主路径会跳进旧群** ✗✗
    //   ⚠️ 短链 `qm.qq.com/q/XXXX` 是**不透明**的 ✗ —— 从链接本身**看不出群号** ✓，
    //   要抓落地页里的 `群号: <digits>` 或 `"groupcode":"<digits>"` 才知道 ✓。
    private let qqGroupNumber = "1051135067"
    private let qqJoinURL = URL(string: "https://qm.qq.com/q/8HfHpTmOzu")
    private let telegramFolderURL = URL(string: "https://t.me/addlist/vQ5-N-_q0qYzNWNl")
    private let gzhArticleURL = URL(string: "https://mp.weixin.qq.com/s/q30q8SpERv2yg_vqSU_G_Q")

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 24) {
                headerIntro

                VStack(alignment: .leading, spacing: 10) {
                    sectionTitle("加入交流")
                    qqCard
                    telegramCard
                }

                VStack(alignment: .leading, spacing: 10) {
                    sectionTitle("关注官方动态")
                    gzhCard
                    douyinCard
                }

            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 32)
        }
        .navigationTitle("加入社群")
        .navigationBarTitleDisplayMode(.inline)
        .sealScreenBackground()
    }

    private var headerIntro: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("和 Seal 用户一起交流")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.primary)
                .singleLine()
            Text("反馈问题 · 分享经验 · 查看动态")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(Color.sealTextSecondary)
                .singleLine()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 6)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.sealTextSecondary)
            .singleLine()
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var gzhCard: some View {
        brandCard(
            brandImage: "BrandWechat",
            title: "关注公众号",
            subtitle: "教程 · 版本通知",
            value: nil,
            action: openGzhArticle
        )
    }

    private var qqCard: some View {
        brandCard(
            brandImage: "BrandQQ",
            title: "加入 QQ 群",
            subtitle: "群内交流与使用反馈",
            value: nil,
            action: joinQQGroup
        )
    }

    private var telegramCard: some View {
        brandCard(
            brandImage: "BrandTelegram",
            title: "加入 Telegram",
            subtitle: "交流群 · 发布频道",
            value: nil,
            action: openTelegramCommunity
        )
    }

    private var douyinCard: some View {
        brandCard(
            brandImage: "BrandDouyin",
            title: "关注抖音",
            subtitle: "视频教程 · 使用技巧",
            value: nil,
            action: openDouyin
        )
    }

    /// 品牌图标卡片：用 QQ、微信、抖音和 Telegram 的品牌图标替代通用 SF Symbol。
    private func brandCard(
        brandImage: String,
        title: String,
        subtitle: String?,
        value: String?,
        isExternal: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                brandIcon(brandImage)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(Color.sealTextSecondary)
                            .singleLine()
                    }
                }
                Spacer(minLength: 8)
                if let value {
                    Text(value)
                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                }
                Image(systemName: isExternal ? "arrow.up.right" : "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .sealContentCard(.standard)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func brandIcon(_ imageName: String) -> some View {
        let image = Image(imageName)
            .resizable()
            .scaledToFit()
            .frame(width: 46, height: 46)

        // Telegram 是透明圆形图标，保留圆形轮廓；QQ 素材是带浅色底的方形 PNG，
        // 需要统一圆角裁切，避免深色模式下浅色底板露成方块。
        if imageName == "BrandTelegram" {
            image
        } else {
            image.clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
    }

    private func joinQQGroup() {
        // qm.qq.com 短链在系统浏览器里会先落到展示群二维码的落地页（即「扫一扫」），
        // 再唤起 QQ；改用 mqqapi scheme 直接打开 QQ 群资料卡，跳过中间落地页。
        let scheme = URL(string: "mqqapi://card/show_pslcard?src_type=internal&version=1&uin=\(qqGroupNumber)&card_type=group&source=external")
        if let scheme {
            UIApplication.shared.open(scheme) { opened in
                if !opened, let fallback = qqJoinURL {
                    openURL(fallback)
                }
            }
        }
    }

    private func openGzhArticle() {
        guard let gzhArticleURL else { return }
        openURL(gzhArticleURL)
    }

    private func openDouyin() {
        if let url = URL(string: "https://v.douyin.com/r5NTxx_Ztyk/") {
            openURL(url)
        }
    }

    private func openTelegramCommunity() {
        guard let telegramFolderURL else { return }
        openURL(telegramFolderURL)
    }

}