import Foundation
import SwiftUI
import UIKit

/// 支持入口只承载用户主动支持；社群交流统一归「加入社群」。
struct SupportSealView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @State private var isRewardPresented = false
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var isAlertPresented = false
    @StateObject private var supporters = SupportersStore()

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                impactSection
                supportSection
                    .padding(.top, 28)
                supportersSection
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 28)
            // iPad 上限制内容最大宽度并居中，与全 App 其他页面一致。
            .sealReadableWidth()
        }
        .scrollBounceBehavior(.basedOnSize)
        .refreshable { await supporters.refresh() }
        .onAppear { Task { await supporters.refresh() } }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await supporters.refresh() }
        }
        .navigationTitle("赞赏作者")
        .navigationBarTitleDisplayMode(.inline)
        .sealScreenBackground()
        .sheet(isPresented: $isRewardPresented) {
            rewardSheet
        }
        .alert(alertTitle, isPresented: $isAlertPresented) {
            Button("好的", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
    }

    private var impactSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("支持的用途")

            HStack(spacing: 0) {
                impactColumn(icon: "wrench.and.screwdriver.fill", title: "持续维护", detail: "持续修问题")
                impactDivider
                impactColumn(icon: "iphone.gen3", title: "系统适配", detail: "跟上新系统")
                impactDivider
                impactColumn(icon: "sparkles", title: "体验打磨", detail: "细节抠到位")
            }
            .frame(height: 104)
            .sealContentCard(cornerRadius: 18)
        }
    }

    private func impactColumn(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.sealAccent)
                .frame(width: 36, height: 36)
                .background(Color.sealAccent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

            VStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.sealTextSecondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 6)
    }

    private var impactDivider: some View {
        Rectangle()
            .fill(Color.sealHairline.opacity(0.7))
            .frame(width: 1)
    }

    private var supportSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("如何支持")

            VStack(spacing: 8) {
                Button {
                    presentRewardSheet()
                } label: {
                    Text("赞赏作者")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.sealAccent)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .contentShape(Rectangle())
                        .background(Color.sealAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityHint("打开微信和支付宝支持方式")

                VStack(spacing: 4) {
                    Text("微信赞赏码 · 支付宝，金额随意，一元也是心意")
                    Text("完全自愿，支持与否都不影响功能。")
                }
                .font(.footnote)
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder
    private var supportersSection: some View {
        if supporters.records.isEmpty == false {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    sectionHeading("特别支持")
                    Spacer(minLength: 0)
                    Text("\(supporters.totalCount ?? supporters.records.count) 位")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(uiColor: .tertiaryLabel))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .padding(.trailing, 4)

                SupportersCarousel(records: supporters.records,
                                   masksNames: supporters.masksNames,
                                   showsAmount: supporters.showsAmount,
                                   style: supporters.carouselStyle,
                                   speed: supporters.carouselSpeed)
            }
            .padding(.top, 28)
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.sealTextSecondary)
            .singleLine()
    }

    private var rewardSheet: some View {
        SealDrawer(heightTier: .reward) {
            VStack(spacing: 12) {
                VStack(spacing: 6) {
                    Text("感谢支持 Seal")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)
                        .singleLine()
                    Text("赞赏请备注 QQ / VX 号，方便感谢您的支持")
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                }
                .padding(.top, 20)

                rewardCode
            }
            .frame(maxWidth: .infinity)
        } footer: {
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Button("支付宝支付") { openAlipay() }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(alipayBlue)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(alipayBlue.opacity(0.12), in: RoundedRectangle(cornerRadius: 13, style: .continuous))

                    Button("打开微信") { openWechat() }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(wechatGreen)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(wechatGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .buttonStyle(.plain)

                Button("关闭") { isRewardPresented = false }
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.sealTextSecondary)
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var rewardCode: some View {
        Group {
            if let image = UIImage(named: "SealCommunityReward") {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                VStack(spacing: 9) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 42, weight: .medium))
                    Text("赞赏码暂不可用")
                        .font(.footnote)
                        .singleLine()
                }
                .foregroundStyle(Color.sealTextSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.sealSurfaceElevated)
            }
        }
        .frame(width: 184, height: 184)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.sealHairline.opacity(0.6), lineWidth: 0.8)
        }
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        .accessibilityLabel("Seal 微信赞赏二维码")
    }

    private var alipayBlue: Color {
        Color(red: 22 / 255.0, green: 119 / 255.0, blue: 1.0)
    }

    private var wechatGreen: Color {
        Color(red: 7 / 255.0, green: 193 / 255.0, blue: 96 / 255.0)
    }

    private func openAlipay() {
        guard let url = URL(string: "https://qr.alipay.com/fkx11863lft7h3izxgreqbe") else { return }
        openURL(url)
    }

    private func presentRewardSheet() {
        isRewardPresented = true
    }

    private func openWechat() {
        guard let url = URL(string: "weixin://") else { return }
        UIApplication.shared.open(url) { opened in
            if !opened {
                Task { @MainActor in
                    presentAlert("无法打开微信", "请先安装微信，或在微信内点右上角「+」→「扫一扫」手动赞赏")
                }
            }
        }
    }

    private func presentAlert(_ title: String, _ message: String) {
        alertTitle = title
        alertMessage = message
        isAlertPresented = true
    }
}

// MARK: - 支持者名单

/// 一条支持记录。接口只需给 `name`、`date`，`amount` 可选。
private struct SupporterRecord: Identifiable, Decodable, Equatable {
    let id: String
    let name: String
    let amount: Double?
    let dateText: String
    let avatarURLString: String?
    let hideAmount: Bool?
    let maskName: Bool?
    /// 服务端标记的匿名记录：公开数据只有「匿名支持者」，不带头像。
    let anonymous: Bool?
    /// 只匿名头像：保留昵称，但用随机匿名头像替代真实头像。
    let anonymousAvatar: Bool?
    /// 匿名默认头像组合（0-11）：6 组低饱和色 × 2 档模糊。
    let avatarVariant: Int?
    let sortKey: TimeInterval

    var avatarURL: URL? {
        guard let avatarURLString, avatarURLString.isEmpty == false else { return nil }
        return URL(string: avatarURLString)
    }

    /// App 内只展示到日，秒级时间仅用于后台与排序。
    var displayDate: String {
        dateText.count >= 10 ? String(dateText.prefix(10)) : dateText
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, amount, date, avatar, anonymous
        case anonymousAvatar = "anonymous_avatar"
        case avatarVariant = "avatar_variant"
        case createdAt = "created_at"
        case hideAmount = "hide_amount"
        case maskName = "mask_name"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = try container.decode(String.self, forKey: .name)
        let rawDate = try container.decodeIfPresent(String.self, forKey: .date) ?? ""
        let rawCreatedAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
        name = decodedName
        amount = try container.decodeIfPresent(Double.self, forKey: .amount)
        dateText = rawDate.isEmpty ? "—" : rawDate
        avatarURLString = try container.decodeIfPresent(String.self, forKey: .avatar)
        hideAmount = try container.decodeIfPresent(Bool.self, forKey: .hideAmount)
        maskName = try container.decodeIfPresent(Bool.self, forKey: .maskName)
        anonymous = try container.decodeIfPresent(Bool.self, forKey: .anonymous)
        anonymousAvatar = try container.decodeIfPresent(Bool.self, forKey: .anonymousAvatar)
        avatarVariant = try container.decodeIfPresent(Int.self, forKey: .avatarVariant)
        sortKey = SupporterRecord.parse(rawCreatedAt ?? rawDate)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? (decodedName + "|" + rawDate)
    }

    /// 支持 `yyyy-MM-dd`、`yyyy-MM-dd HH:mm:ss` 与 ISO8601，解析不了按 0 处理（排最后）。
    private static func parse(_ value: String) -> TimeInterval {
        guard value.isEmpty == false else { return 0 }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return date.timeIntervalSince1970
            }
        }
        return 0
    }
}

/// 赞赏后台可切换的三套轮播方案：步进 / 连续跑马灯 / 下排与上排交替走一格。
private enum SupportersCarouselStyle: String {
    case step
    case marquee
    case sequential
}

/// 源后台维护名单，Seal 进入赞赏页时拉取；成功结果写本地缓存，离线时先显示上次名单。
@MainActor
private final class SupportersStore: ObservableObject {
    /// 名单接口优先走 PHP：它带 no-store，且能带时间戳参数绕开 CDN 缓存；
    /// 静态文件作为兜底。两者都拿不到时才展示本地缓存。
    static let endpoints: [(URL, Bool)] = [
        (URL(string: "https://zs.mjorb.eu.cc/supporters.php")!, true),
        (URL(string: "https://zs.mjorb.eu.cc/supporters.json")!, true),
        (URL(string: "https://app.iseal.eu.cc/supporters.json")!, false)
    ]
    private static let cacheKey = "seal.supporters.cache.v1"
    private static let primaryCacheKey = "seal.supporters.cache.primary.v1"
    private static let maxVisibleCount = 100

    @Published private(set) var records: [SupporterRecord] = []
    @Published private(set) var isLoading = false
    /// 服务端开关：是否在 App 内显示日期。
    @Published private(set) var showsDate = false
    /// 服务端开关：是否在 App 内显示金额。
    @Published private(set) var showsAmount = true
    /// 服务端开关：昵称是否打码。
    @Published private(set) var masksNames = false
    /// 服务端开关：轮播方案（步进 / 连续跑马灯）。
    @Published private(set) var carouselStyle: SupportersCarouselStyle = .step
    @Published private(set) var carouselSpeed: Double = 1
    /// 服务端统计的真实总次数（App 本地最多只留 100 条，计数以服务端为准）。
    @Published private(set) var totalCount: Int?

    init() {
        loadCache()
    }

    func refresh() async {
        guard isLoading == false else { return }
        isLoading = true
        defer { isLoading = false }
        let requestNonce = UUID().uuidString
        for (index, source) in Self.endpoints.enumerated() {
            let (endpoint, needsBuster) = source
            guard index == 0 || !UserDefaults.standard.bool(forKey: Self.primaryCacheKey) else { break }
            var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
            if needsBuster {
                var items = components?.queryItems ?? []
                items.append(URLQueryItem(name: "t", value: requestNonce))
                components?.queryItems = items
            }
            guard let requestURL = components?.url else { continue }
            var request = URLRequest(url: requestURL)
            request.timeoutInterval = 12
            // 同时绕过本地缓存与 CDN：请求头显式要求回源。
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let snapshot = Self.decode(data) else { continue }
            // Compare actual fields so amount-only edits cannot be hidden by coarse revision timestamps.
            if records != snapshot.records { records = snapshot.records }
            if showsDate != snapshot.showsDate { showsDate = snapshot.showsDate }
            if showsAmount != snapshot.showsAmount { showsAmount = snapshot.showsAmount }
            if masksNames != snapshot.masksNames { masksNames = snapshot.masksNames }
            if carouselStyle != snapshot.carouselStyle { carouselStyle = snapshot.carouselStyle }
            if carouselSpeed != snapshot.carouselSpeed { carouselSpeed = snapshot.carouselSpeed }
            if totalCount != snapshot.totalCount { totalCount = snapshot.totalCount }
            let defaults = UserDefaults.standard
            if defaults.data(forKey: Self.cacheKey) != data { defaults.set(data, forKey: Self.cacheKey) }
            defaults.set(index == 0, forKey: Self.primaryCacheKey)
            return
        }
    }

    private func loadCache() {
        guard let data = UserDefaults.standard.data(forKey: Self.cacheKey),
              let snapshot = Self.decode(data) else { return }
        records = snapshot.records
        showsDate = snapshot.showsDate
        showsAmount = snapshot.showsAmount
        masksNames = snapshot.masksNames
        carouselStyle = snapshot.carouselStyle
        carouselSpeed = snapshot.carouselSpeed
        totalCount = snapshot.totalCount
    }

    private struct Snapshot {
        let records: [SupporterRecord]
        let showsDate: Bool
        let showsAmount: Bool
        let masksNames: Bool
        let carouselStyle: SupportersCarouselStyle
        let carouselSpeed: Double
        let totalCount: Int?
    }

    private static func decode(_ data: Data) -> Snapshot? {
        let decoder = JSONDecoder()
        let items: [SupporterRecord]
        var showsDate = false
        var showsAmount = true
        var masksNames = false
        var carouselStyle: SupportersCarouselStyle = .step
        var carouselSpeed: Double = 1
        var totalCount: Int?
        if let payload = try? decoder.decode(SupportersPayload.self, from: data) {
            items = payload.supporters
            showsDate = payload.showDate ?? false
            showsAmount = payload.showAmount ?? true
            masksNames = payload.maskNames ?? false
            carouselStyle = SupportersCarouselStyle(rawValue: payload.carouselStyle ?? "") ?? .step
            if let speed = payload.carouselSpeed, speed.isFinite {
                carouselSpeed = min(2, max(0.5, speed))
            }
            totalCount = payload.count
        } else if let bare = try? decoder.decode([SupporterRecord].self, from: data) {
            items = bare
        } else {
            return nil
        }
        // 统一按时间倒序（最新在前）；同一时间的记录保持接口原始顺序，避免顺序漂移。
        let sorted = Array(items.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.sortKey == rhs.element.sortKey {
                    return lhs.offset < rhs.offset
                }
                return lhs.element.sortKey > rhs.element.sortKey
            }
            .map(\.element)
            .prefix(maxVisibleCount))
        return Snapshot(records: sorted, showsDate: showsDate,
                        showsAmount: showsAmount, masksNames: masksNames,
                        carouselStyle: carouselStyle, carouselSpeed: carouselSpeed, totalCount: totalCount)
    }

    private struct SupportersPayload: Decodable {
        let supporters: [SupporterRecord]
        let updatedAt: String?
        let showDate: Bool?
        let showAmount: Bool?
        let maskNames: Bool?
        let carouselStyle: String?
        let carouselSpeed: Double?
        let count: Int?

        private enum CodingKeys: String, CodingKey {
            case supporters
            case updatedAt = "updated_at"
            case showDate = "show_date"
            case showAmount = "show_amount"
            case maskNames = "mask_names"
            case carouselStyle = "carousel_style"
            case carouselSpeed = "carousel_speed"
            case count
        }
    }
}

// MARK: - 特别感谢轮播

/// 名单多：上排最新、下排更早，两排各自无缝循环；名单少：单行。
/// 每行列数与头像大小完全按可用宽度计算，iPhone、iPad、分屏都自适应。
private struct SupportersCarousel: View {
    let records: [SupporterRecord]
    let masksNames: Bool
    let showsAmount: Bool
    let style: SupportersCarouselStyle
    let speed: Double

    @State private var measuredWidth: CGFloat = 0
    /// 顺序轮播从下排开始，每移动一格就交给另一排。
    @State private var sequentialTrailingActive = true

    private static let minimumCellWidth: CGFloat = 92
    private static let avatarBaseSize: CGFloat = 46
    private static let avatarMaximumSize: CGFloat = 64

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            if width.isFinite, width > 0 {
                carouselContent(width: width)
                    .onChange(of: width, initial: true) { _, newWidth in
                        measuredWidth = newWidth
                    }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: carouselHeight)
        .background(Color.sealSurface)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .task(id: records.map(\.avatarURL)) {
            for record in records {
                guard !Task.isCancelled else { return }
                guard let url = record.avatarURL else { continue }
                _ = await SourceAppIconCache.shared.image(for: url)
            }
        }
    }

    private var carouselHeight: CGFloat {
        guard measuredWidth > 0 else { return 2 * (Self.avatarMaximumSize + 54) }
        let metrics = metrics(for: measuredWidth)
        return metrics.rowHeight * (records.count > metrics.columns ? 2 : 1)
    }

    private func metrics(for width: CGFloat) -> (columns: Int, cellWidth: CGFloat, avatarSize: CGFloat, rowHeight: CGFloat) {
        let columns = max(1, Int(width / Self.minimumCellWidth))
        let cellWidth = width / CGFloat(columns)
        let avatarSize = min(cellWidth, Self.avatarMaximumSize, max(Self.avatarBaseSize, cellWidth * 0.42))
        return (columns, cellWidth, avatarSize, avatarSize + 54)
    }

    private func carouselContent(width: CGFloat) -> some View {
        let (columns, cellWidth, avatarSize, rowHeight) = metrics(for: width)
        let usesTwoRows = records.count > columns
        let leadingCount = records.count / 2 + records.count % 2
        let leading = Array(records.prefix(leadingCount))
        let trailing = Array(records.dropFirst(leadingCount))

        return VStack(spacing: 0) {
            if usesTwoRows {
                if style == .sequential {
                    sequentialRow(records: leading,
                                  direction: .left,
                                  isActive: sequentialTrailingActive == false,
                                  viewportWidth: width,
                                  cellWidth: cellWidth,
                                  avatarSize: avatarSize,
                                  rowHeight: rowHeight)
                        .frame(width: width, height: rowHeight, alignment: .leading)
                        .clipped()
                    sequentialRow(records: trailing,
                                  direction: .right,
                                  isActive: sequentialTrailingActive,
                                  viewportWidth: width,
                                  cellWidth: cellWidth,
                                  avatarSize: avatarSize,
                                  rowHeight: rowHeight)
                        .frame(width: width, height: rowHeight, alignment: .leading)
                        .clipped()
                } else {
                    row(records: leading,
                        direction: .left,
                        usesTwoRows: true,
                        viewportWidth: width,
                        cellWidth: cellWidth,
                        avatarSize: avatarSize,
                        rowHeight: rowHeight)
                        .frame(width: width, height: rowHeight, alignment: .leading)
                        .clipped()
                    // 上下两排之间不再画分隔线。
                    row(records: trailing,
                        direction: .right,
                        usesTwoRows: true,
                        viewportWidth: width,
                        cellWidth: cellWidth,
                        avatarSize: avatarSize,
                        rowHeight: rowHeight)
                        .frame(width: width, height: rowHeight, alignment: .leading)
                        .clipped()
                }
            } else {
                row(records: records,
                    direction: .left,
                    usesTwoRows: false,
                    viewportWidth: width,
                    cellWidth: cellWidth,
                    avatarSize: avatarSize,
                    rowHeight: rowHeight)
                    .frame(width: width, height: rowHeight, alignment: .leading)
                    .clipped()
            }
        }
        .id(PlaybackLayout(width: width, recordIDs: records.map(\.id), style: style, speed: speed))
        .frame(width: width, alignment: .leading)
    }

    private struct PlaybackLayout: Hashable {
        let width: CGFloat
        let recordIDs: [String]
        let style: SupportersCarouselStyle
        let speed: Double
    }

    /// 单行能放下整份名单时居中静止。
    @ViewBuilder
    private func row(records: [SupporterRecord],
                     direction: SupportersDirection,
                     usesTwoRows: Bool,
                     viewportWidth: CGFloat,
                     cellWidth: CGFloat,
                     avatarSize: CGFloat,
                     rowHeight: CGFloat) -> some View {
        if usesTwoRows == false {
            SupportersRow(records: records,
                          masksNames: masksNames,
                          showsAmount: showsAmount,
                          mode: .stationary,
                          viewportWidth: viewportWidth,
                          cellWidth: cellWidth,
                          rowHeight: rowHeight,
                          avatarSize: avatarSize,
                          speed: speed)
        } else if style == .marquee {
            SupportersMarqueeRow(records: records,
                                 masksNames: masksNames,
                                 showsAmount: showsAmount,
                                 direction: direction,
                                 viewportWidth: viewportWidth,
                                 cellWidth: cellWidth,
                                 rowHeight: rowHeight,
                                 avatarSize: avatarSize,
                                 speed: speed)
        } else {
            SupportersRow(records: records,
                          masksNames: masksNames,
                          showsAmount: showsAmount,
                          mode: direction == .left ? .loopLeft : .loopRight,
                          viewportWidth: viewportWidth,
                          cellWidth: cellWidth,
                          rowHeight: rowHeight,
                          avatarSize: avatarSize,
                          speed: speed)
        }
    }

    private func sequentialRow(records: [SupporterRecord],
                               direction: SupportersDirection,
                               isActive: Bool,
                               viewportWidth: CGFloat,
                               cellWidth: CGFloat,
                               avatarSize: CGFloat,
                               rowHeight: CGFloat) -> some View {
        SupportersRow(records: records,
                      masksNames: masksNames,
                      showsAmount: showsAmount,
                      mode: direction == .left ? .loopLeft : .loopRight,
                      viewportWidth: viewportWidth,
                      cellWidth: cellWidth,
                      rowHeight: rowHeight,
                      avatarSize: avatarSize,
                      speed: speed,
                      takesTurn: isActive) {
            sequentialTrailingActive.toggle()
        }
    }
}

private enum SupportersDirection {
    case left, right
}

/// 步进与顺序轮播共用整格移动和首尾衔接逻辑。
private struct SupportersRow: View {
    enum Mode {
        case loopLeft
        case loopRight
        case stationary
    }

    let records: [SupporterRecord]
    let masksNames: Bool
    let showsAmount: Bool
    let mode: Mode
    let viewportWidth: CGFloat
    let cellWidth: CGFloat
    let rowHeight: CGFloat
    let avatarSize: CGFloat
    let speed: Double
    var takesTurn: Bool? = nil
    var onFinished: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = 0
    @Environment(\.scenePhase) private var scenePhase

    private var setWidth: CGFloat { CGFloat(records.count) * cellWidth }
    /// 拷贝多组首尾相接：循环点前后画面一致，两端也不会出现空白。
    private var copies: Int {
        guard reduceMotion == false, mode != .stationary else { return 1 }
        return max(2, Int(ceil(viewportWidth / max(setWidth, 1))) + 1)
    }
    private var displayedRecords: [SupporterRecord] {
        guard copies > 1 else { return records }
        var result: [SupporterRecord] = []
        result.reserveCapacity(records.count * copies)
        for _ in 0..<copies { result.append(contentsOf: records) }
        return result
    }
    /// 用「副本序号 + 记录 id」作身份，名单刷新重排时单元格随记录重建，
    /// 避免复用旧头像状态导致头像与昵称、金额对不上。
    private var keyedRecords: [(key: String, record: SupporterRecord)] {
        let setCount = max(records.count, 1)
        return displayedRecords.enumerated().map { index, record in
            ("\(index / setCount)-\(record.id)", record)
        }
    }
    private var offset: CGFloat {
        guard !reduceMotion || mode == .stationary else { return 0 }
        switch mode {
        case .loopLeft: return -CGFloat(step) * cellWidth
        case .loopRight: return -setWidth + CGFloat(step) * cellWidth
        case .stationary: return max(0, (viewportWidth - setWidth) / 2)
        }
    }

    private var autoScrolls: Bool {
        !reduceMotion && scenePhase == .active && mode != .stationary
            && !records.isEmpty && takesTurn != false
    }

    var body: some View {
        Group {
            if reduceMotion {
                ScrollView(.horizontal, showsIndicators: false) {
                    track
                }
                .frame(height: rowHeight)
            } else {
                track
                    .frame(height: rowHeight)
                    .clipped()
            }
        }
        .overlay(alignment: .leading) { edgeFade(leading: true) }
        .overlay(alignment: .trailing) { edgeFade(leading: false) }
        .task(id: autoScrolls) {
            guard autoScrolls else { return }
            let interval = takesTurn == nil ? 1.8 : 1.05
            let duration = takesTurn == nil ? 0.65 : 0.48
            do {
                while !Task.isCancelled {
                    go(to: step + 1, duration: duration / speed)
                    try await Task.sleep(for: .seconds(interval / speed))
                    try Task.checkCancellation()
                    if step >= records.count { wrapWithoutAnimation() }
                    if let onFinished {
                        onFinished()
                        return
                    }
                }
            } catch {
                if step >= records.count { wrapWithoutAnimation() }
            }
        }
    }

    private var track: some View {
        HStack(spacing: 0) {
            ForEach(keyedRecords, id: \.key) { entry in
                SupporterCell(record: entry.record,
                              masksNames: masksNames,
                              showsAmount: showsAmount,
                              width: cellWidth,
                              height: rowHeight,
                              avatarSize: avatarSize)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .offset(x: offset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func edgeFade(leading: Bool) -> some View {
        LinearGradient(
            stops: [
                .init(color: Color.sealSurface, location: 0),
                .init(color: Color.sealSurface.opacity(0.55), location: 0.45),
                .init(color: Color.sealSurface.opacity(0), location: 1)
            ],
            startPoint: leading ? .leading : .trailing,
            endPoint: leading ? .trailing : .leading
        )
        // 只保留很窄的一层柔化，避免首列长名字被盖出一块“白边”。
        .frame(width: 12)
        .frame(maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private func go(to value: Int, duration: Double) {
        withAnimation(.easeInOut(duration: duration)) {
            step = value
        }
    }

    /// 第 n 步与第 0 步画面完全一致，瞬时归位不会产生可见跳动。
    private func wrapWithoutAnimation() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            step = 0
        }
    }
}

/// 连续跑马灯：匀速、无停顿；上排向左、下排向右，首尾拷贝保证无缝。
private struct SupportersMarqueeRow: View {
    let records: [SupporterRecord]
    let masksNames: Bool
    let showsAmount: Bool
    let direction: SupportersDirection
    let viewportWidth: CGFloat
    let cellWidth: CGFloat
    let rowHeight: CGFloat
    let avatarSize: CGFloat
    let speed: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var scrolled = false

    /// 以每格用时计速，让不同宽度的设备有相同的阅读节奏。
    private var autoScrolls: Bool { !reduceMotion && scenePhase == .active && !records.isEmpty }

    private var setWidth: CGFloat { CGFloat(records.count) * cellWidth }
    private var copies: Int {
        guard reduceMotion == false else { return 1 }
        return max(2, Int(ceil(viewportWidth / max(setWidth, 1))) + 1)
    }
    private var displayedRecords: [SupporterRecord] {
        guard copies > 1 else { return records }
        var result: [SupporterRecord] = []
        result.reserveCapacity(records.count * copies)
        for _ in 0..<copies { result.append(contentsOf: records) }
        return result
    }
    /// 头像、昵称、金额绑定同一条记录：副本序号 + 记录 id 保证刷新重排时单元格随记录重建。
    private var keyedRecords: [(key: String, record: SupporterRecord)] {
        let setCount = max(records.count, 1)
        return displayedRecords.enumerated().map { index, record in
            ("\(index / setCount)-\(record.id)", record)
        }
    }
    private var offset: CGFloat {
        guard !reduceMotion else { return 0 }
        switch direction {
        case .left: return scrolled ? -setWidth : 0
        case .right: return scrolled ? 0 : -setWidth
        }
    }
    private var duration: Double {
        Double(records.count) * 5 / speed
    }

    var body: some View {
        Group {
            if reduceMotion {
                ScrollView(.horizontal, showsIndicators: false) {
                    track
                }
                .frame(height: rowHeight)
            } else {
                track
                    .frame(height: rowHeight)
                    .clipped()
            }
        }
        .overlay(alignment: .leading) { edgeFade(leading: true) }
        .overlay(alignment: .trailing) { edgeFade(leading: false) }
        .task(id: autoScrolls) {
            resetOffset()
            guard autoScrolls else { return }
            while !Task.isCancelled {
                withAnimation(.linear(duration: duration)) { scrolled = true }
                do {
                    try await Task.sleep(for: .seconds(duration))
                } catch { return }
                resetOffset()
                // 保证归位交易先提交，再启动下一圈。
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private func edgeFade(leading: Bool) -> some View {
        LinearGradient(
            stops: [
                .init(color: Color.sealSurface, location: 0),
                .init(color: Color.sealSurface.opacity(0.55), location: 0.45),
                .init(color: Color.sealSurface.opacity(0), location: 1)
            ],
            startPoint: leading ? .leading : .trailing,
            endPoint: leading ? .trailing : .leading
        )
        .frame(width: 12)
        .frame(maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private func resetOffset() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { scrolled = false }
    }

    private var track: some View {
        HStack(spacing: 0) {
            ForEach(keyedRecords, id: \.key) { entry in
                SupporterCell(record: entry.record,
                              masksNames: masksNames,
                              showsAmount: showsAmount,
                              width: cellWidth,
                              height: rowHeight,
                              avatarSize: avatarSize)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .offset(x: offset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}

/// 单个支持者：头像 + 名字 + 金额。
private struct SupporterCell: View {
    let record: SupporterRecord
    let masksNames: Bool
    let showsAmount: Bool
    let width: CGFloat
    let height: CGFloat
    let avatarSize: CGFloat

    /// 头像走共享内存/磁盘缓存，重新进入页面时不再重新下载。
    @State private var avatarImage: UIImage?
    @State private var avatarImageURL: URL?

    var body: some View {
        VStack(spacing: 8) {
            avatarView

            VStack(spacing: 3) {
                Text(displayName)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity)

                if let amountLabel {
                    Text(amountLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.sealTextSecondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(width: width, height: height)
        // 每个单元格一次性光栅化：跑马灯/步进的位移只移动纹理，
        // 不再每帧重绘头像、模糊光晕和文字，降低卡顿与耗电。
        .drawingGroup()
    }

    /// 匿名记录用统一的模糊人影；有头像 URL 用真头像（未加载完先显示首字），否则首字占位。
    /// 头像层始终存在，只切换透明度：避免异步加载完成时插入新视图，
    /// 打断正在运行的跑马灯位移动画（表现为该行头像留在原地不跟随）。
    private var avatarView: some View {
        ZStack {
            if isAnonymousAvatar {
                AnonymousSupporterAvatar(variant: anonymousVariant, size: avatarSize)
            } else {
                initialAvatar
                    .opacity(displayedAvatarImage == nil ? 1 : 0)
                Image(uiImage: displayedAvatarImage ?? Self.transparentImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: avatarSize, height: avatarSize)
                    .clipShape(Circle())
                    .opacity(displayedAvatarImage == nil ? 0 : 1)
            }
        }
        .frame(width: avatarSize, height: avatarSize)
        .task(id: record.avatarURL) {
            guard let url = record.avatarURL else {
                avatarImage = nil
                avatarImageURL = nil
                return
            }
            guard avatarImageURL != url || avatarImage == nil else { return }
            // 换头像时先清空，避免上一张在异步加载期间继续显示在新昵称旁。
            if avatarImageURL != url {
                avatarImage = nil
            }
            avatarImageURL = url
            let image = await SourceAppIconCache.shared.image(for: url)
            guard Task.isCancelled == false, avatarImageURL == url else { return }
            avatarImage = image
        }
    }

    /// 当前应显示的头像；内存缓存命中时同步出图，避免先闪一帧首字。
    private var displayedAvatarImage: UIImage? {
        guard let url = record.avatarURL else { return nil }
        if avatarImageURL == url, let avatarImage { return avatarImage }
        return SourceAppIconCache.shared.cachedImage(for: url)
    }

    /// 透明占位图：让头像 Image 层从首帧起就存在，加载完成后只改图片与透明度。
    private static let transparentImage: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    /// 完全匿名或只匿名头像都走默认头像；旧数据按「匿名支持者 + 无头像」兜底，新数据直接写「匿名」。
    private var isAnonymousAvatar: Bool {
        record.anonymous == true
            || record.anonymousAvatar == true
            || (record.avatarURL == nil && (record.name == "匿名支持者" || record.name == "匿名"))
    }

    /// 旧匿名数据没有组合时，按 id 稳定推导，刷新不会跳变。
    private var anonymousVariant: Int {
        if let variant = record.avatarVariant {
            return min(max(variant, 0), 11)
        }
        let hash = record.id.unicodeScalars.reduce(0) { partial, scalar in
            (partial &* 31 &+ Int(scalar.value)) % 12
        }
        return max(0, hash)
    }

    private var initialAvatar: some View {
        Text(String(displayName.prefix(1)))
            .font(.system(size: max(12, avatarSize * 0.33), weight: .semibold))
            .foregroundStyle(Color.sealTextSecondary)
            .frame(width: avatarSize, height: avatarSize)
            .background(Color.sealSurfaceElevated, in: Circle())
    }

    /// 金额：跟随全局 show_amount 开关；单条 hide_amount 优先隐藏；没填金额则不显示。
    private var amountLabel: String? {
        guard showsAmount, record.hideAmount != true, let amount = record.amount else { return nil }
        let text = amount.truncatingRemainder(dividingBy: 1) == 0
            ? String(Int(amount))
            : String(format: "%.2f", amount)
        return "¥" + text
    }

    /// 打码规则：中间打星、首尾保留；两个字时只留首字，单字原样。
    /// 单条设置优先于全局开关。
    private var displayName: String {
        // 匿名记录统一显示为「匿名」，不再显示完整占位昵称，也不参与打码。
        if record.name == "匿名支持者" { return "匿名" }
        guard record.maskName ?? masksNames else { return record.name }
        let characters = Array(record.name)
        guard characters.count > 1 else { return record.name }
        if characters.count == 2 {
            return String(characters[0]) + "*"
        }
        let stars = String(repeating: "*", count: characters.count - 2)
        return String(characters[0]) + stars + String(characters[characters.count - 1])
    }
}

/// 匿名支持者的默认头像：6 组低饱和色 × 2 档模糊，按 variant 取组合。
/// 色团比头像大一圈，模糊光晕由圆形容器裁掉；尺寸全部按 size 比例推导。
private struct AnonymousSupporterAvatar: View {
    let variant: Int
    let size: CGFloat

    private var slot: Int { min(max(variant, 0), 11) }
    private var palette: AnonymousAvatarPalette {
        AnonymousAvatarPalette.palettes[slot / 2]
    }
    private var blurRatio: CGFloat {
        slot % 2 == 0 ? 0.22 : 0.32
    }

    var body: some View {
        ZStack {
            // 不参与模糊的实心底：模糊后色团边缘仍是半透明，需要它托底避免“透明头像”。
            Circle()
                .fill(palette.base)
            ZStack {
                RadialGradient(
                    stops: [
                        .init(color: palette.light, location: 0),
                        .init(color: .clear, location: 0.60)
                    ],
                    center: UnitPoint(x: 0.32, y: 0.26),
                    startRadius: 0,
                    endRadius: size * 1.35
                )
                RadialGradient(
                    stops: [
                        .init(color: palette.dark, location: 0),
                        .init(color: .clear, location: 0.62)
                    ],
                    center: UnitPoint(x: 0.70, y: 0.78),
                    startRadius: 0,
                    endRadius: size * 1.35
                )
            }
            .frame(width: size * 2, height: size * 2)
            .blur(radius: size * blurRatio)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// 与后台 12 种匿名头像组合对应的 6 组低饱和色。
private struct AnonymousAvatarPalette {
    let light: Color
    let base: Color
    let dark: Color

    private static func hex(_ value: String) -> Color {
        Color(uiColor: UIColor(sealHex: value) ?? .white)
    }

    static let palettes: [AnonymousAvatarPalette] = [
        // 雾蓝
        .init(light: hex("#E6EDF9"), base: hex("#D5E1F3"), dark: hex("#C3D2EA")),
        // 燕麦
        .init(light: hex("#F3EDE2"), base: hex("#E9E0D0"), dark: hex("#DCD0BC")),
        // 鼠尾草
        .init(light: hex("#E5EFE9"), base: hex("#D5E4DB"), dark: hex("#C3D6CB")),
        // 藕紫
        .init(light: hex("#EFE8F5"), base: hex("#E2D7EC"), dark: hex("#D2C4E0")),
        // 陶土
        .init(light: hex("#F6EAE1"), base: hex("#EBD9CC"), dark: hex("#DEC6B6")),
        // 石墨
        .init(light: hex("#EEF0F3"), base: hex("#E0E3E7"), dark: hex("#D0D4D9"))
    ]
}
