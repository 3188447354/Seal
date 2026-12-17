import CryptoKit
import SealOfficialSource
import SwiftUI

/// Host adapter: the official source feature lives in Modules/SealOfficialSource.
/// Only Seal's design system and its existing read-only device lookup stay here.
struct OfficialAppSourceDetailView: View {
    @ObservedObject private var sources: AppSourcesViewModel
    private let dependencies: OfficialSourceDependencies
    private let onOpenDevice: () -> Void
    private let installChannel: (any InstallChannel)?
    private let onImportPackage: (URL) async -> Bool
    private let onImportAccepted: () -> Void
    @State private var presentation: AppSheet?
    @State private var errorMessage: String?
    @State private var ipaExport: SourceIPAExportRequest?
    @State private var pluginShare: SourcePluginShare?
    @State private var selectedVersions: [String: AppSourceVersion] = [:]
    @State private var announcementExpanded = true

    private struct OfficialDetails: Identifiable {
        let id = UUID()
        let app: AppSourceApp
        let source: AppSourceSubscription
        let availability: OfficialSourceApplication
        let version: AppSourceVersion?
    }
    private enum AppSheet: Identifiable {
        case details(OfficialDetails)
        var id: String {
            switch self {
            case .details(let item): "details-" + item.id.uuidString
            }
        }
    }

    init(sources: AppSourcesViewModel, appsViewModel: AppsViewModel, installChannel: (any InstallChannel)?,
         onOpenDevice: @escaping () -> Void, onImportPackage: @escaping (URL) async -> Bool,
         onImportAccepted: @escaping () -> Void) {
        self.sources = sources
        self.installChannel = installChannel
        self.onImportPackage = onImportPackage
        self.onImportAccepted = onImportAccepted
        dependencies = OfficialSourceDependencies(
            service: OfficialSourceAPI(baseURL: SealOfficialSourceEndpoint.baseURL, useQueryRoutes: false,
                diagnostic: { [weak appsViewModel] message in
                    await appsViewModel?.recordSourceRequestDiagnostic(message)
                }),
            orderStore: OfficialSourceOrderStore(origin: SealOfficialSourceEndpoint.baseURL),
            initialCatalog: sources.cachedOfficialApplications,
            initialCategoryOrder: sources.cachedOfficialCategoryOrder,
            restoreCachedCatalog: {
                await sources.loadOfficialPublicCache()
                return sources.cachedOfficialApplications
            },
            loadCatalog: { device in try await sources.loadOfficialSource(deviceIdentifier: device) },
            refreshCatalog: { device in try await sources.loadOfficialSource(deviceIdentifier: device, forceRefresh: true) },
            readCategoryOrder: { sources.cachedOfficialCategoryOrder },
            scheduleExpiryReminder: { entitlement in
                await OfficialSourceExpiryReminder.shared.update(entitlement: entitlement)
            },
            readCachedEntitlement: { device in
                let key = Self.entitlementCacheKey(device: device)
                guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
                return try? JSONDecoder().decode(OfficialSourceEntitlement.self, from: data)
            },
            saveCachedEntitlement: { device, entitlement in
                let key = Self.entitlementCacheKey(device: device)
                if let entitlement, entitlement.ok, entitlement.active,
                   let data = try? JSONEncoder().encode(entitlement) {
                    UserDefaults.standard.set(data, forKey: key)
                } else {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
        ) {
            await sources.officialDeviceIdentifier()
        }
        self.onOpenDevice = onOpenDevice
    }

    private static func entitlementCacheKey(device: String) -> String {
        let origin = SealOfficialSourceEndpoint.baseURL.absoluteString
        let digest = SHA256.hash(data: Data("\(origin)|\(device.lowercased())".utf8))
        let hash = digest.map { String(format: "%02x", $0) }.joined()
        return "Seal.officialSource.access.\(hash)"
    }

    var body: some View {
        OfficialSourceView(dependencies: dependencies, style: style, news: officialNews, onOpenDevice: onOpenDevice) { id in
            guard let source = sources.officialSource,
                  let app = sources.officialCatalogApp(id: id),
                  let version = app.selectedVersion else { return }
            performDownloadAction(app: app, source: source, version: version)
        }
        .sourcePluginShare($pluginShare)
        .modifier(SourceIPAExportPresenter(downloads: sources, request: $ipaExport))
        .sheet(item: $presentation) { item in
            switch item {
            case .details(let item):
                SourceAppProductDetailView(app: item.app,
                    sourceIconURL: item.source.iconURL, sourceFormat: .ningSi,
                    unlockURL: nil,
                    lockedAccessDescriptionOverride: "Seal 官方源按套餐开放访问；购买后，可在有效期内获取源内应用。",
                    availability: (item.availability.locked, item.availability.downloadable),
                    displayedVersion: item.version)
            }
        }
        .alert("无法获取应用", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("知道了", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func performDownloadAction(app: AppSourceApp, source: AppSourceSubscription, version: AppSourceVersion) {
        guard let item = sources.performSourceDownloadAction(app: app, version: version, source: source, onAccessRequired: {
            sources.openSourceDestination($0) { errorMessage = $0 }
        }) else { return }
        Task { @MainActor in
            if item.pluginKind != nil {
                do { pluginShare = try await SourcePluginShare.prepare([item]) }
                catch { errorMessage = error.localizedDescription }
                return
            }
            let error = await sources.importSourceDownload(id: item.id) { url in
                await onImportPackage(url) ? nil : "导入失败，请重试。"
            }
            if let error { errorMessage = error }
            else { onImportAccepted() }
        }
    }

    private var officialNoticeText: String? {
        sources.officialSource?.announcement
    }

    private var officialNews: [OfficialSourceNewsItem] {
        (sources.officialSource?.news ?? [])
            .map { item in
                OfficialSourceNewsItem(
                    id: item.id,
                    title: item.title,
                    caption: item.caption,
                    dateText: item.date.map(beijingSourceDate),
                    imageURL: item.imageURL
                )
            }
    }

    private var style: OfficialSourceStyle {
        OfficialSourceStyle(
            brandImage: Image("SealBrandIcon"),
            accent: .sealAccent,
            surface: .sealSurface,
            pageBackground: .sealBackground,
            elevatedSurface: .sealSurfaceElevated,
            secondaryText: .sealTextSecondary,
            hairline: .sealHairline,
            successText: .sealSuccess,
            warningText: .sealWarning,
            sourceNoticeText: officialNoticeText,
            makeSourceNotice: { text in
                AnyView(SourceNoticeCard(text: text, loadDeviceIdentifier: { await sources.officialDeviceIdentifier() },
                                         announcementExpanded: $announcementExpanded))
            },
            makeNewsSection: { AnyView(OfficialSourceNewsSection(items: $0)) },
            decorate: { view, decoration in
                switch decoration {
                case .readableWidth: AnyView(view.sealReadableWidth())
                case .screen: AnyView(view.sealScreenBackground())
                case .sheet: AnyView(view.sealSheetBackground())
                case .primaryAction: AnyView(view.sealPrimaryAction())
                case .navigationActionLabel: AnyView(view.sealNavigationActionLabel())
                case .card(let radius): AnyView(view.sealListCard(cornerRadius: radius))
                }
            },
            makeDrawer: { drawer in
                let heightTier: SealDrawerHeightTier
                switch drawer.heightTier {
                case .compact: heightTier = .compact
                case .standard: heightTier = .standard
                case .expanded: heightTier = .expanded
                }
                return AnyView(
                    SealDrawer(title: drawer.title, closeTitle: "关闭", closeButtonHeight: 44,
                               onClose: drawer.onClose,
                               heightTier: heightTier,
                               animatesHeightChanges: true) {
                        drawer.content
                    } footer: {
                        drawer.footer
                    }
                )
            },
            makeApplicationRow: { item, actions in
                guard let source = sources.officialSource,
                      let app = sources.officialCatalogApp(id: item.id) else { return AnyView(EmptyView()) }
                return AnyView(SourceAppRow(app: app,
                    source: source,
                    onShowDetails: { version in
                        presentation = .details(OfficialDetails(
                            app: app, source: source, availability: item, version: version
                        ))
                    },
                    onGet: { performDownloadAction(app: app, source: source, version: $0) }, onUnlock: actions.onUnlock,
                    availability: (item.locked, item.downloadable),
                    downloads: sources, ipaExport: $ipaExport,
                    downloadID: AppSourceDownloadStatus.key(app: app, source: source),
                    selectedVersion: $selectedVersions[app.id]))
            }
        )
    }
}

/// 官方源的源公告板块，卡片样式与导入源保持一致：
/// 公告卡片完整展示标题、正文条目（含 UDID 行）和时间；抽屉保留点击查看配图。
private struct OfficialSourceNewsSection: View {
    let items: [OfficialSourceNewsItem]
    @State private var selected: OfficialSourceNewsItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items) { item in
                Button {
                    selected = item
                } label: {
                    OfficialSourceNewsCard(item: item)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 6)
        .sheet(item: $selected) { item in
            OfficialSourceNewsDetail(item: item)
                .presentationDragIndicator(.hidden)
                .sealSheetBackground()
                .sealReadableWidth()
        }
    }
}

private struct OfficialSourceNewsCard: View {
    let item: OfficialSourceNewsItem

    private var caption: String {
        removingDuplicateSourceNoticeLines(item.caption ?? "", alreadyShown: item.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: item.title)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            if !caption.isEmpty {
                SourceAnnouncementTextView(text: caption, font: .footnote)
            }
            if let dateText = item.dateText {
                Text(dateText)
                    .font(.caption)
                    .foregroundStyle(Color.sealTextSecondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 32)
        .padding(.vertical, 12)
        .overlay(alignment: .trailing) {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.sealTextSecondary)
                .padding(.trailing, 12)
        }
        .sealListCard(cornerRadius: 20)
    }
}

/// 官方源公告抽屉可查看正文和配图。
private struct OfficialSourceNewsDetail: View {
    @Environment(\.dismiss) private var dismiss
    let item: OfficialSourceNewsItem

    var body: some View {
        SealDrawer(
            title: item.title,
            showsFooter: false,
            onClose: { dismiss() },
            heightTier: .standard
        ) {
            VStack(alignment: .leading, spacing: 14) {
                if let imageURL = item.imageURL {
                    AsyncImage(url: imageURL) { phase in
                        if case .success(let image) = phase {
                            image.resizable().scaledToFill()
                        } else {
                            Color.sealAccent.opacity(0.12)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                if let dateText = item.dateText {
                    Text(dateText)
                        .font(.caption)
                        .foregroundStyle(Color.sealTextSecondary)
                }
                if let caption = item.caption {
                    SourceAnnouncementTextView(
                        text: removingDuplicateSourceNoticeLines(caption, alreadyShown: item.title),
                        color: nil
                    )
                }
            }
        } footer: {
            EmptyView()
        }
    }
}

