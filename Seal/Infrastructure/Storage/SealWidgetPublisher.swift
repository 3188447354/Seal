import Foundation
import WidgetKit

enum SealWidgetPublisher {
    static func applicationID(_ app: AppRecord) -> String {
        (app.mappedBundleIdentifier ?? app.originalBundleIdentifier).lowercased()
    }

    static func snapshot(from records: [AppRecord]) -> SealWidgetSnapshot {
        let installed = records.filter(\.belongsInInstalledList)
        let runtimeBundleID = Bundle.main.bundleIdentifier?.lowercased()
        let seal = installed.filter {
            $0.isSeal && applicationID($0) == runtimeBundleID
                && !$0.hasPendingSelfUpdateSource && $0.replacesInstalledAppID == nil
        }.compactMap { item($0) }.max { $0.expiresAt < $1.expiresAt }

        let eligibleRecords = installed.filter {
            !$0.isSeal && ($0.usesImportedSigningCertificate
                || $0.accountID != nil || $0.capabilityValidationStatus == "已按 Apple App ID 与描述文件校验")
        }
        let needsCertificateExpiry = eligibleRecords.contains {
            $0.usesImportedSigningCertificate && $0.expiryDate == nil && $0.provisioningProfileExpirationDate == nil
        }
        let certificates = needsCertificateExpiry ? ((try? ImportedSigningCertificate.loadAll()) ?? []) : []
        let eligible = eligibleRecords.compactMap { app in
            let certificateExpiry = app.usesImportedSigningCertificate
                ? ImportedSigningCertificate.matching(app, in: certificates)?.expires : nil
            return item(app, certificateExpiry: certificateExpiry)
        }.sorted { ($0.expiresAt, $0.id) < ($1.expiresAt, $1.id) }
        var seen = Set<String>()
        return SealWidgetSnapshot(seal: seal ?? SealWidgetSnapshot.installedSealProfile(), apps: eligible.filter { seen.insert($0.id).inserted })
    }

    static func reloadTimelines() {
        WidgetCenter.shared.reloadTimelines(ofKind: SealWidgetSnapshot.widgetKind)
        WidgetCenter.shared.reloadTimelines(ofKind: SealWidgetSnapshot.overviewKind)
    }

    static func desktopConfigurations() async throws -> (small: Int, medium: Int) {
        let kinds: [String]
        if #available(iOS 18.0, *) {
            kinds = try await WidgetCenter.shared.currentConfigurations().map(\.kind)
        } else {
            kinds = try await withCheckedThrowingContinuation { continuation in
                WidgetCenter.shared.getCurrentConfigurations { result in
                    continuation.resume(with: result.map { $0.map(\.kind) })
                }
            }
        }
        return (kinds.filter { $0 == SealWidgetSnapshot.widgetKind }.count,
                kinds.filter { $0 == SealWidgetSnapshot.overviewKind }.count)
    }

    private static func item(_ record: AppRecord, certificateExpiry: Date? = nil) -> SealWidgetSigningRecord? {
        guard let expiry = record.expiryDate ?? record.provisioningProfileExpirationDate ?? certificateExpiry else { return nil }
        return SealWidgetSigningRecord(
            id: applicationID(record), name: record.isSeal ? "Seal" : record.displayName,
            startsAt: record.provisioningProfileCreationDate, expiresAt: expiry
        )
    }
}
