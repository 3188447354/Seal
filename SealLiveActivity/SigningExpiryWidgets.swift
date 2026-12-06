import AppIntents
import OSLog
import SwiftUI
import UIKit
import WidgetKit

struct WidgetSignedApp: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "已签名应用")
    static let defaultQuery = WidgetSignedAppQuery()
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct WidgetSignedAppQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [WidgetSignedApp] {
        // Keep a saved selection identifiable even after the underlying record is removed.
        let apps = SealWidgetSnapshot.readForDisplay().overviewCandidates
        return identifiers.map { id in
            WidgetSignedApp(id: id, name: apps.first { $0.id == id }?.name ?? "应用已移除")
        }
    }

    func suggestedEntities() async throws -> [WidgetSignedApp] {
        SealWidgetSnapshot.readForDisplay().overviewCandidates.map { WidgetSignedApp(id: $0.id, name: $0.name) }
    }
}

struct SigningOverviewIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "设置应用签名倒计时组件"
    static let description = IntentDescription("留空时显示 Seal 和最早到期的两个已签名应用。也可以自选最多三项。")

    @Parameter(title: "第一个应用") var first: WidgetSignedApp?
    @Parameter(title: "第二个应用") var second: WidgetSignedApp?
    @Parameter(title: "第三个应用") var third: WidgetSignedApp?
    var selectedIDs: [String] { [first?.id, second?.id, third?.id].compactMap { $0 } }
}

private struct SigningEntry: TimelineEntry {
    private static let logger = Logger(subsystem: "com.mjorb.seal", category: "SigningWidgetTimeline")
    let date: Date
    let records: [SealWidgetSigningRecord]

    var palette: SigningWidgetPalette = .automatic
    var background: Data? = nil
    var photoTone = SigningWidgetPhotoTone()
    var contrastLevel = 0

    static func timeline(
        _ records: [SealWidgetSigningRecord], palette: SigningWidgetPalette, background: Data?,
        contrastLevel: Int, kind: String
    ) -> Timeline<Self> {
        let now = Date()
        Self.logger.info("组件时间线 \(kind, privacy: .public)，签名记录数 \(records.count, privacy: .public)")
        let photoTone = background.map { SigningWidgetPhotoTone(measuring: $0) } ?? SigningWidgetPhotoTone()
        if records.isEmpty {
            let entry = Self(date: now, records: [], palette: palette, background: background,
                             photoTone: photoTone, contrastLevel: contrastLevel)
            return Timeline(entries: [entry], policy: .after(now.addingTimeInterval(15 * 60)))
        }
        let horizon = now.addingTimeInterval(8 * 86_400)
        var updates: Set<Date> = [now]
        for record in records {
            var date = now
            while let change = SigningExpiryCountdown.nextDisplayChange(until: record.expiresAt, after: date),
                  change > date, change <= horizon {
                updates.insert(change)
                date = change
            }
        }
        let entries = updates.sorted().map {
            Self(date: $0, records: records, palette: palette, background: background,
                 photoTone: photoTone, contrastLevel: contrastLevel)
        }
        let refreshDate = now.addingTimeInterval(25 * 3_600)
        return Timeline(entries: entries, policy: .after(refreshDate))
    }

    static func demo(at date: Date = .now, palette: SigningWidgetPalette = .automatic) -> Self {
        .init(date: date, records: zip(["Seal", "Renew", "Thrive"], [96, 8, 48]).map { value in
            .init(id: value.0.lowercased(), name: value.0, startsAt: date.addingTimeInterval(Double(value.1 - 168) * 3_600),
                  expiresAt: date.addingTimeInterval(Double(value.1) * 3_600))
        }, palette: palette)
    }
}

private extension SigningEntry {
    static func snapshot(records: [SealWidgetSigningRecord], family: SealWidgetPhotoFamily, preview: Bool) -> Self {
        let appearance = SealWidgetSnapshot.backgroundAppearance(for: family)
        let photo = appearance.photoID.flatMap { SealWidgetBackgrounds.image($0) }
        let photoTone = photo.map { SigningWidgetPhotoTone(measuring: $0) } ?? SigningWidgetPhotoTone()
        if preview {
            var entry = demo(palette: appearance.palette)
            entry.background = photo
            entry.photoTone = photoTone
            entry.contrastLevel = appearance.contrastLevel
            return entry
        }
        return Self(date: .now, records: records, palette: appearance.palette,
                    background: photo, photoTone: photoTone, contrastLevel: appearance.contrastLevel)
    }

    static func timeline(records: [SealWidgetSigningRecord], family: SealWidgetPhotoFamily) -> Timeline<Self> {
        let appearance = SealWidgetSnapshot.backgroundAppearance(for: family)
        return timeline(records, palette: appearance.palette,
                        background: appearance.photoID.flatMap { SealWidgetBackgrounds.image($0) },
                        contrastLevel: appearance.contrastLevel, kind: family.widgetKind)
    }
}

private struct SealExpiryProvider: TimelineProvider {
    func placeholder(in context: Context) -> SigningEntry { .demo() }

    func getSnapshot(in context: Context, completion: @escaping (SigningEntry) -> Void) {
        let records = context.isPreview ? [] : SealWidgetSnapshot.sealForDisplay().map { [$0] } ?? []
        completion(.snapshot(records: records, family: .small, preview: context.isPreview))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SigningEntry>) -> Void) {
        let snapshot = SealWidgetSnapshot.readForTimeline(kind: SealWidgetSnapshot.widgetKind)
        completion(SigningEntry.timeline(records: snapshot.seal.map { [$0] } ?? [], family: .small))
    }
}

private struct SigningOverviewProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> SigningEntry { .demo() }

    func snapshot(for configuration: SigningOverviewIntent, in context: Context) async -> SigningEntry {
        let records = context.isPreview ? [] : SealWidgetSnapshot.readForDisplay().selected(configuration.selectedIDs)
        return .snapshot(records: records, family: .medium, preview: context.isPreview)
    }

    func timeline(for configuration: SigningOverviewIntent, in context: Context) async -> Timeline<SigningEntry> {
        let snapshot = SealWidgetSnapshot.readForTimeline(kind: SealWidgetSnapshot.overviewKind)
        return SigningEntry.timeline(records: snapshot.selected(configuration.selectedIDs), family: .medium)
    }
}

struct SealExpiryWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SealWidgetSnapshot.widgetKind, provider: SealExpiryProvider()) { entry in
            SigningWidgetCard(date: entry.date, records: entry.records, palette: entry.palette, small: true,
                              photo: entry.background.flatMap { UIImage(data: $0) },
                              photoTone: entry.photoTone, contrastLevel: entry.contrastLevel)
                .widgetURL(SealWidgetSnapshot.route(for: entry.records.first?.id))
        }
        .configurationDisplayName("Seal 签名到期")
        .description("查看 Seal 自身剩余有效期。")
        .supportedFamilies([.systemSmall])
        .contentMarginsDisabled()
    }
}

struct SigningOverviewWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: SealWidgetSnapshot.overviewKind, intent: SigningOverviewIntent.self, provider: SigningOverviewProvider()) { entry in
            SigningWidgetCard(date: entry.date, records: entry.records, palette: entry.palette, small: false,
                              photo: entry.background.flatMap { UIImage(data: $0) },
                              photoTone: entry.photoTone, contrastLevel: entry.contrastLevel)
                .widgetURL(SealWidgetSnapshot.route())
        }
        .configurationDisplayName("应用签名倒计时")
        .description("查看 Seal 和 已签名应用的有效期，可编辑选择最多三项。")
        .supportedFamilies([.systemMedium])
        .contentMarginsDisabled()
    }
}
