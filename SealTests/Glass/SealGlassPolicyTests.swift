import Foundation
import Testing
@testable import Seal

struct SealGlassPolicyTests {
    // MARK: - 指定名单识别

    @Test
    func designatedAppsMatchByOriginalBundleIdentifier() {
        #expect(kind(original: "com.tencent.xin") == .weChat)
        #expect(kind(original: "com.tencent.mqq") == .qq)
        #expect(kind(original: "COM.TENCENT.XIN") == .weChat)
    }

    @Test
    func nonDesignatedAppsAreNeverMatched() {
        #expect(kind(original: "com.example.app") == nil)
        #expect(kind(original: "com.tencent.xin2") == nil)
        #expect(kind(original: "com.tencent.mqq2") == nil)
        // 原始 ID 是别的应用时，mapped/preferred 也不是指定名单前缀，不得命中。
        #expect(kind(original: "com.example.app", mapped: "com.example.app.team") == nil)
    }

    @Test
    func sealSignedClonesMatchByMappedPrefix() {
        #expect(kind(original: "com.tencent.xin", mapped: "com.tencent.xin.TEAM000001") == .weChat)
        #expect(kind(original: "com.tencent.mqq", mapped: "com.tencent.mqq.seal.TEAM000001") == .qq)
        #expect(kind(original: "com.tencent.xin", preferred: "com.tencent.xin.clone") == .weChat)
    }

    @Test
    func recoveredRecordsMatchByMappedOrPreferredPrefix() {
        // 恢复记录原始 ID 可能不是指定 ID 本身，靠 mapped/preferred 前缀兜底。
        #expect(kind(original: "com.tencent.xin.seal.TEAM000001") == .weChat)
        #expect(kind(original: "unknown", mapped: "com.tencent.mqq.TEAM000001") == .qq)
        #expect(kind(original: "unknown", preferred: "com.tencent.xin") == .weChat)
    }

    @Test
    func targetUsesMappedBundleIdentifierAndRecordVersion() {
        let record = makeRecord(
            original: "com.tencent.xin",
            mapped: "com.tencent.xin.TEAM000001",
            version: "8.0.81"
        )
        let target = SealGlassPolicy.target(forRecord: record)
        #expect(target?.kind == .weChat)
        #expect(target?.bundleIdentifier == "com.tencent.xin.TEAM000001")
        #expect(target?.version == "8.0.81")
        #expect(target?.source == .sealSigned)
    }

    @Test
    func targetIsNilForNonDesignatedRecord() {
        let record = makeRecord(original: "com.example.app", mapped: nil, version: "1.0")
        #expect(SealGlassPolicy.target(forRecord: record) == nil)
    }

    @Test
    func recoveredRecordWithEmptyVersionHasUnknownVersion() {
        let record = makeRecord(original: "com.tencent.mqq", mapped: "com.tencent.mqq.TEAM000001", version: "")
        #expect(SealGlassPolicy.target(forRecord: record)?.version == nil)
    }

    // MARK: - App Store 版行

    @Test
    func appStoreRowAppearsWhenProbedAndNoSameIdentifierRecord() {
        let targets = SealGlassPolicy.appStoreTargets(
            probedKinds: [.weChat, .qq],
            installedRecords: []
        )
        #expect(targets.map(\.bundleIdentifier) == ["com.tencent.xin", "com.tencent.mqq"])
        #expect(targets.allSatisfy { $0.source == .appStore && $0.version == nil })
    }

    @Test
    func appStoreRowSuppressedWhenSameIdentifierRecordInstalled() {
        let record = makeRecord(original: "com.tencent.xin", mapped: nil, version: "8.0.81")
        let targets = SealGlassPolicy.appStoreTargets(
            probedKinds: [.weChat],
            installedRecords: [record]
        )
        #expect(targets.isEmpty)
    }

    @Test
    func sealSignedCloneDoesNotSuppressAppStoreRow() {
        // Seal 签多开的实际 ID 带后缀，与 App Store 版同 ID 不是一回事，两行并存。
        let record = makeRecord(
            original: "com.tencent.xin",
            mapped: "com.tencent.xin.TEAM000001",
            version: "8.0.81"
        )
        let targets = SealGlassPolicy.appStoreTargets(
            probedKinds: [.weChat],
            installedRecords: [record]
        )
        #expect(targets.map(\.bundleIdentifier) == ["com.tencent.xin"])
    }

    @Test
    func unprobedKindsGetNoAppStoreRow() {
        #expect(SealGlassPolicy.appStoreTargets(probedKinds: [], installedRecords: []).isEmpty)
    }

    // MARK: - 版本门槛

    @Test
    func versionGateAcceptsMinimumAndNewer() {
        #expect(gate(kind: .weChat, version: "8.0.81") == .allowed)
        #expect(gate(kind: .weChat, version: "8.0.82") == .allowed)
        #expect(gate(kind: .qq, version: "9.3.95") == .allowed)
        #expect(gate(kind: .qq, version: "9.4.0") == .allowed)
    }

    @Test
    func versionGateRejectsOlderAppVersions() {
        #expect(gate(kind: .weChat, version: "8.0.80") == .appTooOld(minimum: "8.0.81"))
        #expect(gate(kind: .qq, version: "9.3.94") == .appTooOld(minimum: "9.3.95"))
    }

    @Test
    func versionGateDoesNotGuessUnknownAppVersion() {
        #expect(gate(kind: .weChat, version: nil) == .unknown)
        #expect(gate(kind: .qq, version: "") == .unknown)
        #expect(gate(kind: .weChat, version: "not-a-version") == .unknown)
    }

    @Test
    func versionGateRejectsOlderSystem() {
        #expect(
            SealGlassPolicy.versionGate(kind: .weChat, appVersion: "8.0.81", systemMajorVersion: 26)
                == .systemTooOld(minimumMajor: 27)
        )
        #expect(
            SealGlassPolicy.versionGate(kind: .weChat, appVersion: nil, systemMajorVersion: 27)
                == .unknown
        )
    }

    // MARK: - diagnostic 分类

    @Test
    func diagnosticKeywordsMapToCategories() {
        #expect(category("hotd0g-unavailable: channel closed") == .channelUnavailable)
        #expect(category("application-identifier is wildcard") == .unsupportedSigningForm)
        #expect(category("carrier-not-set") == .carrierNotSet)
        #expect(category("mmexpt-not-found") == .experimentCacheNotFound)
        #expect(category("qq-account-not-found") == .experimentCacheNotFound)
        #expect(category("target-running") == .targetRunning)
        #expect(category("container-not-found") == .containerNotFound)
        #expect(category("something else") == .unknown)
        #expect(category("") == .unknown)
    }

    @Test
    func specificDiagnosticWinsOverBroadCarrierKeyword() {
        #expect(category("carrier ok but target-running") == .targetRunning)
        #expect(category("carrier: mmexpt-not-found") == .experimentCacheNotFound)
    }

    @Test
    func diagnosticClassificationUsesFirstLineOnly() {
        // 首行是分类词，后面是诊断日志正文；正文里的词不能抢分类。
        #expect(category("qq-write-failed: changed=0\ncarrier ready, target-running no") == .unknown)
        #expect(category("container-not-found: no container\nqq-account-not-found in log body") == .containerNotFound)
        #expect(category("hotd0g-backoff: backing off") == .channelUnavailable)
    }

    @Test
    func failureCodesAreStableAndUnique() {
        let categories: [SealGlassFailureCategory] = [
            .channelUnavailable, .unsupportedSigningForm, .carrierNotSet,
            .experimentCacheNotFound, .versionTooOld, .targetRunning,
            .containerNotFound, .unknown
        ]
        let codes = categories.map(\.code)
        #expect(Set(codes).count == codes.count)
        #expect(codes.allSatisfy { $0.hasPrefix("SEAL-GLASS-") })
    }

    @Test
    func failureWordingDistinguishesCategories() {
        let target = SealGlassTarget(
            kind: .weChat,
            bundleIdentifier: "com.tencent.xin",
            displayName: "微信",
            version: nil,
            source: .appStore
        )
        let carrier = SealGlassPolicy.failure(category: .carrierNotSet, target: target, enabling: true)
        #expect(carrier.code == "SEAL-GLASS-003")
        #expect(carrier.reason.contains("载体文件夹"))
        // 载体自动从 iCloud 云盘获取，没有选文件夹界面，文案不许误导。
        #expect(carrier.reason.contains("iCloud 云盘"))
        #expect(carrier.reason.contains("选择一个文件夹") == false)
        let running = SealGlassPolicy.failure(category: .targetRunning, target: target, enabling: false)
        #expect(running.title == "无法关闭液态玻璃")
        #expect(running.reason.contains("完全退出"))
    }

    // MARK: - 夹具

    private func kind(
        original: String,
        mapped: String? = nil,
        preferred: String? = nil
    ) -> SealGlassAppKind? {
        SealGlassPolicy.kind(
            originalBundleIdentifier: original,
            mappedBundleIdentifier: mapped,
            preferredBundleIdentifier: preferred
        )
    }

    private func gate(kind: SealGlassAppKind, version: String?) -> SealGlassVersionGate {
        SealGlassPolicy.versionGate(kind: kind, appVersion: version, systemMajorVersion: 27)
    }

    private func category(_ diagnostic: String) -> SealGlassFailureCategory {
        SealGlassPolicy.category(forDiagnostic: diagnostic)
    }

    private func makeRecord(original: String, mapped: String?, version: String) -> AppRecord {
        AppRecord(
            originalBundleIdentifier: original,
            mappedBundleIdentifier: mapped,
            name: "测试应用",
            version: version,
            buildNumber: "1",
            size: 0,
            state: .installed,
            ipaRelativePath: "",
            importedAt: Date(timeIntervalSince1970: 0)
        )
    }
}
