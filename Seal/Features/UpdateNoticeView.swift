import SwiftUI
import UniformTypeIdentifiers

struct UpdateNoticeView: View {
    let notice: UpdateNotice
    let applications: [AppRecord]
    let onDismiss: () -> Void
    let onImport: (URL) -> Void
    let onRenew: () -> Void

    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .largeTitle) private var versionSize = 34.0
    @ScaledMetric(relativeTo: .headline) private var notesTitleSize = 18.0
    @State private var importsUpdate = false
    @State private var exportsRecords = false
    @State private var exportDocument = UpdateRecordsDocument(data: Data())
    @State private var failure: String?
    @State private var headerHeight: CGFloat = 0
    @State private var notesHeight: CGFloat = 0

    var body: some View {
        SealDrawer(
            scrollsContent: true, heightTier: preferredHeight,
            showsGrabber: !notice.isRequired, horizontalPadding: 20,
            fixedHeader: AnyView(header)
        ) {
            notes
        } footer: {
            Button {
                openURL(notice.externalDownloadURL) { accepted in
                    if !accepted { failure = "无法打开下载页面，请稍后重试。" }
                }
            } label: {
                Label("前往下载", systemImage: "arrow.up.right")
                    .labelStyle(.reverseTitleAndIcon)
            }
            .buttonStyle(SealPrimaryActionStyle(cornerRadius: 14, minimumHeight: 50, showsShadow: false))
        }
        .interactiveDismissDisabled(notice.isRequired)
        .fileImporter(isPresented: $importsUpdate, allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .zip]) { result in
            switch result {
            case .success(let url): onImport(url)
            case .failure(let error): failure = error.localizedDescription
            }
        }
        .fileExporter(isPresented: $exportsRecords, document: exportDocument, contentType: .json, defaultFilename: "Seal-应用记录.json") { result in
            if case .failure(let error) = result { failure = error.localizedDescription }
        }
        .alert("未能完成操作", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) { Button("知道了") { failure = nil } } message: { Text(failure ?? "") }
    }

    private var preferredHeight: SealDrawerHeightTier {
        let natural = headerHeight + notesHeight + 110
        if notesHeight == 0 || natural > SealDrawerHeightTier.updateMedium.height { return .updateLong }
        return natural <= SealDrawerHeightTier.updateShort.height ? .updateShort : .updateMedium
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("软件更新")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.sealTextSecondary)
                .padding(.top, 4)
                .padding(.bottom, 5)
            Text("Seal \(notice.version)")
                .font(.system(size: versionSize, weight: .bold))
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 4)
            Text("当前版本 \(Version.current)")
                .font(.footnote)
                .foregroundStyle(Color.sealTextSecondary)
            Text(notice.isRequired ? "更新后即可继续使用 Seal。" : "新版本现已发布。")
                .font(.subheadline)
                .padding(.top, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 44)
        .padding(.bottom, 10)
        .overlay(alignment: .topTrailing) {
            if notice.isRequired {
                Menu {
                    Button("导入 Seal 更新包", systemImage: "square.and.arrow.down") { importsUpdate = true }
                    Button("紧急续签", systemImage: "arrow.clockwise", action: onRenew)
                    Button("导出应用记录", systemImage: "square.and.arrow.up", action: exportRecords)
                } label: {
                    headerIcon("ellipsis")
                }
                .accessibilityLabel("应急操作")
            } else {
                Button(action: onDismiss) { headerIcon("xmark") }
                    .accessibilityLabel("稍后更新")
            }
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
    }

    private func headerIcon(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color.sealTextSecondary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("更新内容")
                .font(.system(size: notesTitleSize, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 4)
            ForEach(Array(UpdateNoticeContentPolicy.blocks(from: notice.message, version: notice.version).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let value):
                    inlineMarkdown(value).font(.subheadline.weight(.semibold))
                        .accessibilityAddTraits(.isHeader).padding(.top, 8)
                case .item(let marker, let value):
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text(marker).foregroundStyle(Color.sealTextSecondary)
                        inlineMarkdown(value)
                    }
                    .font(.subheadline)
                case .paragraph(let value):
                    inlineMarkdown(value).font(.subheadline)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { notesHeight = $0 }
    }

    private func inlineMarkdown(_ value: String) -> Text {
        var rendered = (try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(value)
        let links = rendered.runs.filter { $0.link != nil }.map(\.range)
        for range in links { rendered[range].link = nil }
        return Text(rendered)
    }

    private func exportRecords() {
        let records = applications.map {
            UpdateRecordsDocument.Record(name: $0.displayName, bundleIdentifier: $0.mappedBundleIdentifier ?? $0.originalBundleIdentifier,
                                         version: $0.version, expiresAt: $0.expiryDate ?? $0.provisioningProfileExpirationDate)
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            exportDocument = UpdateRecordsDocument(data: try encoder.encode(records))
            exportsRecords = true
        } catch { failure = "无法生成应用记录，请稍后重试。" }
    }
}

private struct UpdateRecordsDocument: FileDocument {
    struct Record: Encodable {
        let name: String
        let bundleIdentifier: String
        let version: String
        let expiresAt: Date?
    }

    static let readableContentTypes: [UTType] = [.json]
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private extension LabelStyle where Self == ReverseUpdateLabelStyle {
    static var reverseTitleAndIcon: Self { Self() }
}

private struct ReverseUpdateLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.title
            configuration.icon
        }
    }
}

struct AnnouncementsNoticeView: View {
    let announcements: [SealClientConfiguration.Announcement]
    @Binding var hidesAnnouncements: Bool
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var titleFocused: Bool
    @ScaledMetric(relativeTo: .headline) private var headlineSize = 20.0
    @State private var appeared = false
    @State private var detailsHeight: CGFloat = 112
    @State private var currentPage = 0

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.opacity(appeared ? 0.34 : 0)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                let availableHeight = max(0, geometry.size.height - 24)
                let contentLimit = max(80, availableHeight - (hasMultiplePages ? 200 : 152))
                ViewThatFits(in: .vertical) {
                    VStack(spacing: 12) {
                        header
                        pages
                            .frame(height: min(detailsHeight, contentLimit))
                        footer
                    }
                    .padding(20)
                    compactHeightLayout
                        .frame(maxHeight: availableHeight)
                }
                .frame(maxWidth: 360)
                .background(Color.sealSurface, in: RoundedRectangle(cornerRadius: 26))
                .overlay {
                    RoundedRectangle(cornerRadius: 26)
                        .strokeBorder(Color.sealHairline, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .opacity(appeared ? 1 : 0)
                .scaleEffect(appeared || reduceMotion ? 1 : 0.97)
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape, onDismiss)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            withAnimation(.easeOut(duration: reduceMotion ? 0 : 0.20)) { appeared = true }
            titleFocused = true
        }
    }

    private var hasMultiplePages: Bool { announcements.count > 1 }

    private var header: some View {
        HStack(spacing: 4) {
            Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
            Text("公告")
                .font(.subheadline.weight(.medium))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
                .frame(maxWidth: .infinity)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.sealTextSecondary)
            .accessibilityLabel("关闭公告")
        }
    }

    private var pages: some View {
        Group {
            if hasMultiplePages {
                TabView(selection: $currentPage) {
                    ForEach(Array(announcements.enumerated()), id: \.element.id) { index, announcement in
                        scrollableDetails(announcement).tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            } else if let announcement = announcements.first {
                scrollableDetails(announcement)
            }
        }
        .background {
            // Measure at the actual text width so paging keeps the same controls in place.
            ZStack(alignment: .topLeading) {
                ForEach(announcements) { details($0) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                detailsHeight = height
            }
            .hidden()
            .accessibilityHidden(true)
        }
    }

    private var compactHeightLayout: some View {
        VStack(spacing: 12) {
            header
            pages
            footer
        }
        .padding(20)
    }

    private func scrollableDetails(_ announcement: SealClientConfiguration.Announcement) -> some View {
        ScrollView {
            details(announcement)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func details(_ announcement: SealClientConfiguration.Announcement) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(announcement.title)
                .font(.system(size: headlineSize, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(announcement.body)
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .textSelection(.enabled)
            if let url = announcement.detailURL {
                Link(destination: url) {
                    Label("查看详情", systemImage: "arrow.up.right")
                        .labelStyle(.reverseTitleAndIcon)
                }
                .font(.subheadline.weight(.semibold))
                .padding(.top, 4)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        VStack(spacing: 4) {
            if hasMultiplePages {
                HStack(spacing: 4) {
                    pageButton(offset: -1, icon: "chevron.left", label: "上一条")
                    Text("\(currentPage + 1)/\(announcements.count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Color.sealTextSecondary)
                        .fixedSize()
                        .frame(minWidth: 38)
                        .accessibilityLabel("第 \(currentPage + 1) 条，共 \(announcements.count) 条")
                    pageButton(offset: 1, icon: "chevron.right", label: "下一条")
                }
                .frame(maxWidth: .infinity)
            }
            Button {
                hidesAnnouncements.toggle()
            } label: {
                Label(
                    hasMultiplePages ? "不再显示这些公告" : "不再显示此公告",
                    systemImage: hidesAnnouncements ? "checkmark.square" : "square"
                )
                .font(.footnote)
                .foregroundStyle(Color.sealTextSecondary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(hidesAnnouncements ? .isSelected : [])
        }
    }

    private func pageButton(offset: Int, icon: String, label: LocalizedStringKey) -> some View {
        let targetPage = currentPage + offset
        let isAvailable = announcements.indices.contains(targetPage)
        return Button {
            guard isAvailable else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                currentPage = targetPage
            }
        } label: {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isAvailable ? Color.sealTextSecondary : Color.sealTextSecondary.opacity(0.35))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
        .accessibilityLabel(label)
    }
}
