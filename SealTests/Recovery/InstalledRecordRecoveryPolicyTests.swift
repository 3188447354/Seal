import Foundation
import Testing
@testable import Seal

/// 设备端扫回判据（`InstalledRecordRecoveryPolicy`）的单测。
///
/// 背景（2026-09-25 用户反馈）：「只卸载了 Seal，其他 Seal 签名的 App 没卸载，
/// 重装 Seal 后它们进不了已安装列表」。记录（`Seal.sqlite`）随 Seal 一起没了，
/// 新版 Seal 签名应用可由设备上的逐应用安装标记识别。
///
/// 这条链路会**写记录**，而它的错法**不崩、不编译失败，只在真机上多造或少造记录** ——
/// 多造 = 列表里出现点开就报错的僵尸；少造 = 用户的应用永远回不来。
/// 所以每一条边界都必须在这里钉死。
struct InstalledRecordRecoveryPolicyTests {
    // MARK: - 反推原始 Bundle ID

    @Test
    func stripsSealTeamSuffix() {
        #expect(InstalledRecordRecoveryPolicy.originalBundleIdentifier(
            fromMapped: "com.example.demo.seal.ABCDE12345",
            teamIdentifier: "ABCDE12345"
        ) == "com.example.demo")
        // Team 大小写不同也要能剥掉。
        #expect(InstalledRecordRecoveryPolicy.originalBundleIdentifier(
            fromMapped: "com.example.demo.seal.abcde12345",
            teamIdentifier: "ABCDE12345"
        ) == "com.example.demo")
    }

    @Test
    func stripsExactTeamSuffixUsedByCurrentSigningDefault() {
        #expect(InstalledRecordRecoveryPolicy.originalBundleIdentifier(
            fromMapped: "com.example.demo.ABCDE12345",
            teamIdentifier: "ABCDE12345"
        ) == "com.example.demo")
        // 若 IPA 原始 ID 本身以 Team 字符串结尾，新签名默认会再追加一次；恢复只剥一层。
        #expect(InstalledRecordRecoveryPolicy.originalBundleIdentifier(
            fromMapped: "com.example.demo.ABCDE12345.ABCDE12345",
            teamIdentifier: "ABCDE12345"
        ) == "com.example.demo.ABCDE12345")
    }

    /// 没有可信 Team 时无法判断 `.seal.<TeamID>` 是工具添加还是原始 ID，必须保留完整值。
    @Test
    func doesNotGuessAtLegacySuffixWithoutTrustedTeam() {
        #expect(InstalledRecordRecoveryPolicy.originalBundleIdentifier(
            fromMapped: "com.mjorb.seal.apps.seal.ABCDE12345",
            teamIdentifier: nil
        ) == "com.mjorb.seal.apps.seal.ABCDE12345")
    }

    @Test
    func preservesAnyNonemptyBundleIdentifier() {
        #expect(InstalledRecordRecoveryPolicy.originalBundleIdentifier(
            fromMapped: "com.example.demo",
            teamIdentifier: "ABCDE12345"
        ) == "com.example.demo")
        // 格式不完整或 Team 不匹配时不猜它的含义，保留设备真实 ID。
        #expect(InstalledRecordRecoveryPolicy.originalBundleIdentifier(
            fromMapped: ".seal.ABCDE12345",
            teamIdentifier: "ABCDE12345"
        ) == ".seal.ABCDE12345")
        #expect(InstalledRecordRecoveryPolicy.originalBundleIdentifier(
            fromMapped: "com.example.demo.OTHERTEAM",
            teamIdentifier: "ABCDE12345"
        ) == "com.example.demo.OTHERTEAM")
        #expect(InstalledRecordRecoveryPolicy.originalBundleIdentifier(
            fromMapped: "   ",
            teamIdentifier: "ABCDE12345"
        ) == nil)
    }

    // MARK: - 候选筛选

    @Test
    func restoresMarkedDeviceAppsAndKeepsTheirActualIdentity() throws {
        let context = makeContext(teams: [])
        let app = DeviceInstalledApplicationSummary(
            bundleIdentifier: "com.example.demo.TEAM123456",
            displayName: "示例应用",
            shortVersion: "2.4.1",
            buildNumber: "241",
            profileValidated: true,
            sealManagedMarkerVersion: SealInstalledAppMarker.version
        )
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [app],
            profiles: [],
            context: context
        )

        #expect(drafts.count == 1)
        #expect(drafts.first?.bundleIdentifier == app.bundleIdentifier)
        #expect(drafts.first?.displayName == "示例应用")
        #expect(drafts.first?.teamIdentifier == nil)
        let record = InstalledRecordRecoveryPolicy.makeRecord(from: try #require(drafts.first), accountID: nil)
        #expect(record.state == .installed)
        #expect(record.name == "示例应用")
        #expect(record.version == "2.4.1")
        #expect(record.buildNumber == "241")
        #expect(record.signedIPARelativePath == nil)
        #expect(record.signingTeamID == nil)
        #expect(record.needsIPAImport)
    }

    @Test
    func installedAppInventoryDoesNotDependOnProfileDump() throws {
        let bundleIdentifier = "com.example.demo.TEAM123456"
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [makeInstalledApp(bundleIdentifier)],
            profiles: nil,
            context: makeContext(teams: ["TEAM123456"])
        )

        let draft = try #require(drafts.first)
        #expect(draft.bundleIdentifier == bundleIdentifier)
        #expect(draft.originalBundleIdentifier == "com.example.demo")
        #expect(draft.teamIdentifier == "TEAM123456")
        #expect(draft.profileUUID == nil)
        #expect(draft.profileExpirationDate == nil)
    }

    @Test
    func recoversMarkedAppFromLocalInventoryWithoutProfileFlag() throws {
        let bundleIdentifier = "com.example.demo.TEAM123456"
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [makeInstalledApp(bundleIdentifier, validated: false)],
            profiles: nil,
            context: makeContext(teams: ["TEAM123456"])
        )

        let draft = try #require(drafts.first)
        #expect(draft.originalBundleIdentifier == "com.example.demo")
        #expect(draft.teamIdentifier == "TEAM123456")
    }

    @Test
    func SealMarkerRecoversAnUnmappedBundleIdentifierFromLocalInventory() throws {
        let app = DeviceInstalledApplicationSummary(
            bundleIdentifier: "org.example.folia",
            displayName: "Folia",
            shortVersion: "2.0",
            buildNumber: "20",
            profileValidated: nil,
            teamIdentifier: "TEAM123456",
            sealManagedMarkerVersion: SealInstalledAppMarker.version
        )
        let draft = try #require(InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [app],
            profiles: nil,
            context: makeContext(teams: ["TEAM123456"])
        ).first)

        #expect(draft.bundleIdentifier == "org.example.folia")
        #expect(draft.originalBundleIdentifier == "org.example.folia")
        #expect(draft.teamIdentifier == "TEAM123456")
        let record = InstalledRecordRecoveryPolicy.makeRecord(
            from: draft,
            accountID: nil
        )
        #expect(record.installedAppMarkerVersion == SealInstalledAppMarker.version)
        #expect(record.certificateSerialNumber == nil)
        #expect(record.isSealManagedRenewalCandidate)
    }

    @Test
    func localSigningTeamResolvesMarkedAppWithoutProfileDump() throws {
        let bundleIdentifier = "org.example.folia"
        let application = DeviceInstalledApplicationSummary(
            bundleIdentifier: bundleIdentifier,
            displayName: "Folia",
            shortVersion: "2.0",
            buildNumber: "20",
            profileValidated: nil,
            teamIdentifier: "TEAM123456",
            sealManagedMarkerVersion: SealInstalledAppMarker.version
        )
        let draft = try #require(InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [application],
            profiles: nil,
            context: makeContext(teams: ["TEAM123456"])
        ).first)

        #expect(draft.bundleIdentifier == bundleIdentifier)
        #expect(draft.teamIdentifier == "TEAM123456")
    }

    @Test
    func localAndPairedInventoriesMergeWithoutLosingIdentityOrProfileState() throws {
        let local = DeviceInstalledApplicationSummary(
            bundleIdentifier: "org.example.folia",
            displayName: "Folia",
            shortVersion: "2.0",
            buildNumber: "20",
            profileValidated: nil,
            teamIdentifier: "TEAM123456"
        )
        let paired = DeviceInstalledApplicationSummary(
            bundleIdentifier: "org.example.folia",
            displayName: "Folia Player",
            shortVersion: "2.1",
            buildNumber: "21",
            profileValidated: true
        )
        let pairedOnly = DeviceInstalledApplicationSummary(
            bundleIdentifier: "com.example.second",
            displayName: "Second App",
            shortVersion: "1.0",
            buildNumber: "10",
            profileValidated: true
        )

        let merged = try #require(InstalledRecordRecoveryPolicy.mergeInstalledApplications(
            local: [local],
            paired: [paired, pairedOnly]
        ))

        #expect(merged.count == 2)
        let folia = try #require(merged.first { $0.bundleIdentifier == local.bundleIdentifier })
        #expect(folia.displayName == "Folia Player")
        #expect(folia.teamIdentifier == "TEAM123456")
        #expect(folia.profileValidated == true)
        #expect(folia.shortVersion == "2.1")
    }

    @Test
    func recoveredRecordCarriesProfileEntitlementsForRenewalWithoutIPA() throws {
        let bundleIdentifier = "org.example.folia.TEAM123456"
        let binding = ProvisioningProfileBinding(
            bundleIdentifier: bundleIdentifier,
            profileUUID: "PROFILE-1",
            profileName: "Folia Profile",
            teamIdentifier: "TEAM123456",
            creationDate: Date(timeIntervalSince1970: 1_700_000_000),
            expirationDate: Date(timeIntervalSince1970: 1_700_600_000),
            certificateSerialNumbers: ["ABC123"],
            deviceIdentifiers: ["DEVICE12345"],
            entitlements: [
                "application-identifier": .string("TEAM123456.org.example.folia.TEAM123456"),
                "get-task-allow": .bool(true)
            ]
        )
        let profile = DeviceProvisioningProfileSummary(
            bundleIdentifier: bundleIdentifier,
            teamIdentifier: "TEAM123456",
            uuid: binding.profileUUID,
            name: binding.profileName,
            creationDate: binding.creationDate,
            expirationDate: binding.expirationDate,
            binding: binding
        )
        let draft = try #require(InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [makeInstalledApp(bundleIdentifier)],
            profiles: [profile],
            context: makeContext(teams: ["TEAM123456"])
        ).first)
        let record = InstalledRecordRecoveryPolicy.makeRecord(
            from: draft,
            accountID: UUID(),
        )

        #expect(record.signingTargets.count == 1)
        #expect(record.signingTargets.first?.entitlements == binding.entitlements)
        #expect(ProfileOnlyRenewalPolicy.evaluate(app: record)
                == .eligible(targetBundleIdentifiers: [bundleIdentifier]))
    }

    @Test
    func restoresOriginalBundleIdentifierFromSealMappedIDUsingKnownAccountTeam() throws {
        let mappedBundleIdentifier = "app.folia.major.seal.TEAM123456"
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [makeInstalledApp(mappedBundleIdentifier)],
            profiles: [],
            context: makeContext(teams: ["TEAM123456"])
        )

        let draft = try #require(drafts.first)
        #expect(draft.originalBundleIdentifier == "app.folia.major")
        #expect(draft.bundleIdentifier == mappedBundleIdentifier)
        #expect(draft.teamIdentifier == "TEAM123456")

        let record = InstalledRecordRecoveryPolicy.makeRecord(from: draft, accountID: nil)
        #expect(record.originalBundleIdentifier == "app.folia.major")
        #expect(record.mappedBundleIdentifier == mappedBundleIdentifier)
        #expect(record.needsIPAImport)
        #expect(record.signedIPARelativePath == nil)
    }

    @Test
    func doesNotStripMappedBundleIdentifierWithoutKnownTeam() throws {
        let mappedBundleIdentifier = "app.folia.major.seal.TEAM123456"
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [makeInstalledApp(mappedBundleIdentifier)],
            profiles: [],
            context: makeContext(teams: [])
        )

        let draft = try #require(drafts.first)
        #expect(draft.originalBundleIdentifier == mappedBundleIdentifier)
        #expect(draft.teamIdentifier == nil)
    }

    @Test
    func ignoresUnvalidatedAppsAndAlreadyKnownOrDismissedApps() {
        let context = makeContext(
            known: ["com.example.known"],
            dismissed: ["com.example.dismissed"],
            teams: []
        )
        let apps = [
            makeInstalledApp("com.example.store", validated: false, marked: false),
            makeInstalledApp("com.example.known"),
            makeInstalledApp("com.example.dismissed"),
            makeInstalledApp("com.mjorb.seal")
        ]

        #expect(InstalledRecordRecoveryPolicy.drafts(
            installedApplications: apps,
            profiles: [],
            context: context
        ).isEmpty)
    }

    @Test
    func markedAppCanUseTrustedProfileWithoutProfileValidatedFlag() throws {
        let bundleIdentifier = "com.example.demo.TEAM123456"
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [makeInstalledApp(bundleIdentifier, validated: false)],
            profiles: [makeProfile(bundleID: bundleIdentifier, team: "TEAM123456")],
            context: makeContext(teams: ["TEAM123456"])
        )

        let draft = try #require(drafts.first)
        #expect(draft.bundleIdentifier == bundleIdentifier)
        #expect(draft.teamIdentifier == "TEAM123456")
    }

    @Test
    func unvalidatedAppWithForeignProfileIsNotRecovered() {
        let bundleIdentifier = "com.example.demo.OTHER12345"
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [makeInstalledApp(bundleIdentifier, validated: false, marked: false)],
            profiles: [makeProfile(bundleID: bundleIdentifier, team: "OTHER12345")],
            context: makeContext(teams: ["TEAM123456"])
        )

        #expect(drafts.isEmpty)
    }

    @Test
    func sameTeamOrValidatedProfileDoesNotAdmitAnUnmarkedApp() {
        let team = "TEAM123456"
        let apps = [
            makeInstalledApp("com.example.testflight", marked: false),
            DeviceInstalledApplicationSummary(
                bundleIdentifier: "com.example.other.\(team)",
                displayName: "Other Installer",
                shortVersion: "1.0",
                buildNumber: "1",
                profileValidated: false,
                teamIdentifier: team
            )
        ]
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: apps,
            profiles: apps.map { makeProfile(bundleID: $0.bundleIdentifier, team: team) },
            context: makeContext(teams: [team])
        )

        #expect(drafts.isEmpty)
    }

    @Test
    func prefersExactProfileAndMergesOnlyConsistentProfileFields() throws {
        let context = makeContext(teams: [])
        let profile = makeProfile(bundleID: "com.example.*", team: "TEAM123456")
        let app = makeInstalledApp("com.example.demo")
        let draft = try #require(InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [app],
            profiles: [profile],
            context: context
        ).first)
        #expect(draft.teamIdentifier == "TEAM123456")
        #expect(draft.profileUUID == profile.uuid)
        #expect(draft.profileExpirationDate == profile.expirationDate)

        let exactProfile = makeProfile(bundleID: "com.example.demo", team: "OTHERTEAM1")
        let exactOverridesWildcard = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [app],
            profiles: [profile, exactProfile],
            context: context
        )
        #expect(exactOverridesWildcard.first?.teamIdentifier == "OTHERTEAM1")
        #expect(exactOverridesWildcard.first?.profileUUID == exactProfile.uuid)
        #expect(exactOverridesWildcard.first?.profileExpirationDate == exactProfile.expirationDate)

        let sameTeam = InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [app],
            profiles: [
                makeProfile(bundleID: "com.example.demo", team: "TEAM123456"),
                makeProfile(bundleID: "com.example.demo", team: "team123456")
            ],
            context: context
        )
        #expect(sameTeam.first?.teamIdentifier == "TEAM123456")
        #expect(sameTeam.first?.originalBundleIdentifier == "com.example.demo")
        #expect(sameTeam.first?.profileUUID == nil)
        #expect(sameTeam.first?.profileName == "Seal Profile")
        #expect(sameTeam.first?.profileCreationDate == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(sameTeam.first?.profileExpirationDate == Date(timeIntervalSince1970: 1_700_600_000))
    }

    @Test
    func recoveredOriginalBundleIDAllowsReimportToReplaceTheInstalledRecord() throws {
        let mappedBundleIdentifier = "com.example.demo.TEAM123456"
        let draft = try #require(InstalledRecordRecoveryPolicy.drafts(
            installedApplications: [makeInstalledApp(mappedBundleIdentifier)],
            profiles: [
                makeProfile(bundleID: "com.example.*", team: "TEAM123456"),
                makeProfile(bundleID: mappedBundleIdentifier, team: "TEAM123456")
            ],
            context: makeContext(teams: [])
        ).first)
        let recovered = InstalledRecordRecoveryPolicy.makeRecord(from: draft, accountID: nil)
        let parsed = ParsedIPA(
            name: "Demo",
            bundleIdentifier: "com.example.demo",
            version: "2.0",
            buildNumber: "2",
            fileSize: 10,
            iconData: nil,
            extensions: [],
            entitlementKeys: [],
            importWarnings: []
        )

        #expect(draft.originalBundleIdentifier == "com.example.demo")
        #expect(ImportReplacementPolicy.installedReplacementCandidate(
            for: parsed,
            in: [recovered]
        )?.id == recovered.id)
    }

    private func makeInstalledApp(
        _ bundleID: String,
        validated: Bool = true,
        marked: Bool = true
    ) -> DeviceInstalledApplicationSummary {
        DeviceInstalledApplicationSummary(
            bundleIdentifier: bundleID,
            displayName: bundleID,
            shortVersion: "1.0",
            buildNumber: "1",
            profileValidated: validated,
            sealManagedMarkerVersion: marked ? SealInstalledAppMarker.version : nil
        )
    }

    @Test
    func buildsDraftForUnknownSealSignedProfileOfTrustedTeam() {
        let context = makeContext(teams: ["ABCDE12345"])
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: [makeProfile(bundleID: "com.example.demo.seal.ABCDE12345", team: "ABCDE12345")],
            context: context
        )
        #expect(drafts.count == 1)
        #expect(drafts.first?.bundleIdentifier == "com.example.demo.seal.ABCDE12345")
        #expect(drafts.first?.originalBundleIdentifier == "com.example.demo")
        #expect(drafts.first?.teamIdentifier == "ABCDE12345")
        #expect(drafts.first?.displayName == "com.example.demo")
    }

    @Test
    func recoversOtherToolBundleIDFormatsWithoutRewritingThem() {
        let context = makeContext(teams: ["ABCDE12345"])
        let installedBundleIDs = [
            "com.example.demo",
            "com.example.demo.ABCDE12345",
            "com.vendor.application.custom-name",
        ]
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: installedBundleIDs.map {
                makeProfile(bundleID: $0, team: "ABCDE12345")
            },
            context: context
        )
        let expected = installedBundleIDs.sorted()
        #expect(drafts.map(\.bundleIdentifier) == expected)
        #expect(drafts.map(\.originalBundleIdentifier) == [
            "com.example.demo",
            "com.example.demo",
            "com.vendor.application.custom-name",
        ])
    }

    @Test
    func skipsBundleIdentifierAlreadyCoveredByARecord() {
        let context = makeContext(
            known: ["com.example.demo.seal.ABCDE12345"],
            teams: ["ABCDE12345"]
        )
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: [makeProfile(bundleID: "com.example.demo.seal.ABCDE12345", team: "ABCDE12345")],
            context: context
        )
        #expect(drafts.isEmpty)
    }

    /// 用户主动从已安装列表移除过的，扫回**必须尊重那次删除** ——
    /// 否则「删一次、下次启动又回来一次」，永远删不掉。
    @Test
    func respectsDismissedTombstones() {
        let context = makeContext(
            dismissed: ["com.example.demo.seal.ABCDE12345"],
            teams: ["ABCDE12345"]
        )
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: [makeProfile(bundleID: "com.example.demo.seal.ABCDE12345", team: "ABCDE12345")],
            context: context
        )
        #expect(drafts.isEmpty)
    }

    /// Seal 自己由 `SelfAppRegistrar` 专门管理；扫回再造一条只会得到
    /// 「两条都叫 Seal」的重复记录。
    @Test
    func neverRecoversSealItself() {
        let context = makeContext(teams: ["ABCDE12345"])
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: [
                makeProfile(bundleID: "com.mjorb.seal", team: "ABCDE12345"),
                makeProfile(bundleID: "com.mjorb.seal.ABCDE12345", team: "ABCDE12345"),
                makeProfile(bundleID: "com.mjorb.seal.seal.ABCDE12345", team: "ABCDE12345"),
            ],
            context: context
        )
        #expect(drafts.isEmpty)
    }

    @Test
    func doesNotExcludeAnotherAppJustBecauseItsIDStartsWithSealBundleID() {
        let context = makeContext(teams: ["ABCDE12345"])
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: [makeProfile(bundleID: "com.mjorb.seal.helper", team: "ABCDE12345")],
            context: context
        )
        #expect(drafts.map(\.bundleIdentifier) == ["com.mjorb.seal.helper"])
    }

    /// 设备端 dump 出来的是**全部**描述文件（含别的工具、旧账号留下的）。
    /// Team 是唯一能证明「这份 profile 属于当前这批账号/记录」的证据。
    @Test
    func rejectsProfilesFromUntrustedTeam() {
        let context = makeContext(teams: ["ABCDE12345"])
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: [makeProfile(bundleID: "com.example.demo.OTHERTEAM", team: "OTHERTEAM")],
            context: context
        )
        #expect(drafts.isEmpty)
        // 没有 Team 的描述文件同样不可信。
        let noTeam = InstalledRecordRecoveryPolicy.drafts(
            profiles: [makeProfile(bundleID: "com.example.demo", team: nil)],
            context: context
        )
        #expect(noTeam.isEmpty)
    }

    /// 不能只看 Bundle ID 前缀推断扩展；设备端安装查询负责确认候选是否为独立 App。
    @Test
    func doesNotGuessExtensionsFromBundleIDPrefixes() {
        let context = makeContext(teams: ["ABCDE12345"])
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: [
                makeProfile(bundleID: "com.example.demo", team: "ABCDE12345"),
                makeProfile(bundleID: "com.example.demo.share", team: "ABCDE12345"),
            ],
            context: context
        )
        #expect(drafts.map(\.bundleIdentifier) == ["com.example.demo", "com.example.demo.share"])
    }

    /// LockDown 路径同一份 profile 会落 raw + plist 两份 ⇒ 必须按 Bundle ID 去重。
    @Test
    func deduplicatesDuplicateProfileDumps() {
        let context = makeContext(teams: ["ABCDE12345"])
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: [
                makeProfile(bundleID: "com.example.demo.seal.ABCDE12345", team: "ABCDE12345"),
                makeProfile(bundleID: "com.example.demo.seal.ABCDE12345", team: "ABCDE12345"),
            ],
            context: context
        )
        #expect(drafts.count == 1)
    }

    @Test
    func sortsDraftsSoTheProbeOrderIsReproducible() {
        let context = makeContext(teams: ["ABCDE12345"])
        let drafts = InstalledRecordRecoveryPolicy.drafts(
            profiles: [
                makeProfile(bundleID: "com.zeta.app.seal.ABCDE12345", team: "ABCDE12345"),
                makeProfile(bundleID: "com.alpha.app.seal.ABCDE12345", team: "ABCDE12345"),
            ],
            context: context
        )
        #expect(drafts.map(\.bundleIdentifier) == [
            "com.alpha.app.seal.ABCDE12345",
            "com.zeta.app.seal.ABCDE12345",
        ])
    }

    // MARK: - 折成记录：身份必须诚实

    @Test
    func skipsRecordWhenTheAppIsNotActuallyInstalled() {
        let draft = makeDraft()
        #expect(InstalledRecordRecoveryPolicy.makeRecord(
            from: draft,
            installedOnDevice: false,
            accountID: nil
        ) == nil)
    }

    /// 🔴 这条是整条链路里最容易「好心办坏事」的地方：扫回的记录**从来没有过本地 IPA**，
    /// 所以不能带任何「已签名产物」的痕迹 —— 否则下游会拿一个不存在的文件去签名/安装。
    @Test
    func recoveredRecordCarriesNoSignedArtifactTraces() {
        let draft = makeDraft()
        let record = InstalledRecordRecoveryPolicy.makeRecord(
            from: draft,
            installedOnDevice: true,
            accountID: nil
        )
        #expect(record != nil)
        #expect(record?.needsIPAImport == true)
        guard let record else { return }
        #expect(record.signedIPARelativePath == nil)
        #expect(record.signedIPASHA256 == nil)
        #expect(record.signedArtifactStatus == nil)
        #expect(record.hasSignedArtifact == false)
        #expect(record.signingTargets.isEmpty)
        #expect(record.extensions.isEmpty)
    }

    /// 🔴 证书序列号必须留空。
    ///
    /// 描述文件里的 `DeveloperCertificates` 是**授权列表**，不是**实际签名者**。
    /// 一旦填上，两处破坏性链路会立刻选中这条记录：
    /// ① 证书轮换的「自动重签受影响应用」（它没有本地 IPA ⇒ 必然抛 `SEAL-RECOVER-002`）；
    /// ② 撤销证书的确认弹窗会承诺「这 N 个应用会被自动重新签名安装」，而其中有一个
    ///    永远不会成功 —— 那就是弹窗骗人。
    @Test
    func recoveredRecordNeverClaimsACertificateSerialNumber() {
        let draft = makeDraft()
        let record = InstalledRecordRecoveryPolicy.makeRecord(
            from: draft,
            installedOnDevice: true,
            accountID: nil
        )
        #expect(record?.certificateSerialNumber == nil)
    }

    @Test
    func profileOnlyRecoveryRetainsIdentityWithoutClaimingSealManagement() {
        let draft = makeDraft()
        let accountID = UUID()
        let record = InstalledRecordRecoveryPolicy.makeRecord(
            from: draft,
            installedOnDevice: true,
            accountID: accountID
        )
        #expect(record != nil)
        guard let record else { return }
        #expect(record.state == .installed)
        #expect(record.belongsInInstalledList == false)
        #expect(record.belongsInUnsignedList == false)
        #expect(record.isSeal == false)
        // 设备上**实际**的 Bundle ID 必须填：缺了它点续签会抛 `SEAL-BUNDLE-002`。
        #expect(record.mappedBundleIdentifier == draft.bundleIdentifier)
        #expect(record.originalBundleIdentifier == draft.originalBundleIdentifier)
        #expect(record.preferredBundleIdentifier == draft.bundleIdentifier)
        #expect(record.signingTeamID == draft.teamIdentifier)
        #expect(record.accountID == accountID)
        #expect(record.provisioningProfileUUID == draft.profileUUID)
        #expect(record.expiryDate == draft.profileExpirationDate)
        // 我们只知道它现在装着，不知道什么时候装的。
        #expect(record.lastInstalledAt == nil)
        #expect(record.signedDeviceIdentifier == nil)
        #expect(record.importWarnings == [InstalledRecordRecoveryPolicy.recoveryWarning])
    }

    /// 占位路径必须落在**这次**的 id 目录下，而且**绝不能**指向任何真实文件。
    @Test
    func placeholderIPAPathIsScopedToTheRecordIDAndDoesNotExist() {
        let id = UUID()
        let record = InstalledRecordRecoveryPolicy.makeRecord(
            from: makeDraft(),
            installedOnDevice: true,
            accountID: nil,
            id: id
        )
        #expect(record?.ipaRelativePath == "Apps/\(id.uuidString)/Original.ipa")
        #expect(record?.ipaRelativePath.isEmpty == false)
    }

    // MARK: - 上下文构造

    @Test
    func contextCollectsKnownBundleIdentifiersIncludingExtensions() {
        let record = AppRecord(
            originalBundleIdentifier: "com.example.demo",
            mappedBundleIdentifier: "com.example.demo.seal.ABCDE12345",
            name: "示例",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            signingTeamID: "abcde12345",
            ipaRelativePath: "Apps/Test/Original.ipa",
            importedAt: Date(),
            extensions: [
                AppExtensionRecord(
                    name: "Share",
                    originalBundleIdentifier: "com.example.demo.share",
                    // 真实映射：扩展挂在**主 App 映射后**的 ID 下面（`BundleIDMapper.extensionBundleID`）。
                    mappedBundleIdentifier: "com.example.demo.seal.ABCDE12345.share"
                ),
            ]
        )
        let context = InstalledRecordRecoveryPolicy.context(
            records: [record],
            accountTeamIdentifiers: ["FGHIJ67890"],
            dismissedBundleIdentifiers: [],
            sealCanonicalBundleIdentifier: "com.mjorb.seal"
        )
        // 主 App 与扩展都算「已覆盖」。
        #expect(context.knownBundleIdentifiers.contains("com.example.demo.seal.abcde12345"))
        #expect(context.knownBundleIdentifiers.contains("com.example.demo.seal.abcde12345.share"))
        // Team 统一大写：记录的 Team 与账号的 Team 要能对上。
        #expect(context.knownTeamIdentifiers == ["ABCDE12345", "FGHIJ67890"])
        #expect(context.sealCanonicalBundleIdentifier == "com.mjorb.seal")
    }

    /// `Context` 的**归一化必须由类型自己保证**，不能靠调用方记得 ——
    /// 传原始值（Team 段大写）进来，两张表也必须是归一化后的形态。
    /// 2026-09-25 CI 实测：手搓 `Context` 传原始值会让 `known` / `dismissed`
    /// 两条闸门同时失效（静默多建记录）。
    @Test
    func contextNormalizesWhateverItIsGiven() {
        let raw = InstalledRecordRecoveryPolicy.Context(
            knownBundleIdentifiers: ["com.example.demo.seal.ABCDE12345"],
            knownTeamIdentifiers: ["abcde12345"],
            dismissedBundleIdentifiers: ["com.example.demo.other.seal.ABCDE12345"],
            sealCanonicalBundleIdentifier: "com.mjorb.seal"
        )
        #expect(raw.knownBundleIdentifiers == ["com.example.demo.seal.abcde12345"])
        #expect(raw.knownTeamIdentifiers == ["ABCDE12345"])
        #expect(raw.dismissedBundleIdentifiers == ["com.example.demo.other.seal.abcde12345"])
        // Team 归一化规则本身（`Context.init` 与 `context(...)` 共用这一处出处）。
        #expect(InstalledRecordRecoveryPolicy.normalizedTeamIdentifier("  abcde12345 ") == "ABCDE12345")
        #expect(InstalledRecordRecoveryPolicy.normalizedTeamIdentifier("   ") == nil)
        #expect(InstalledRecordRecoveryPolicy.normalizedTeamIdentifier(nil) == nil)
        // 与 `context(...)` 产出的形态一致 ⇒ 两条构造路径不会分叉
        //（同一批原始值分别喂给两条路径，结果必须相等）。
        let viaContext = InstalledRecordRecoveryPolicy.context(
            records: [],
            accountTeamIdentifiers: ["abcde12345"],
            dismissedBundleIdentifiers: ["com.example.demo.other.seal.ABCDE12345"],
            sealCanonicalBundleIdentifier: "com.mjorb.seal"
        )
        #expect(raw.knownTeamIdentifiers == viaContext.knownTeamIdentifiers)
        #expect(raw.dismissedBundleIdentifiers == viaContext.dismissedBundleIdentifiers)
    }

    // MARK: - 摘要

    @Test
    func summaryOnlyLogsWhenThereWasSomethingToSay() {
        var summary = InstalledRecordRecoverySummary()
        #expect(summary.shouldLog == false)
        summary.candidates = 2
        #expect(summary.shouldLog)
        var iconsUpdated = InstalledRecordRecoverySummary()
        iconsUpdated.iconsUpdated = 1
        #expect(iconsUpdated.shouldLog)
        var failed = InstalledRecordRecoverySummary()
        failed.stage = "failed-save"
        #expect(failed.shouldLog)
    }

    @Test
    func summaryMessageNamesTheStageAndTheFirstError() {
        var summary = InstalledRecordRecoverySummary()
        summary.candidates = 3
        summary.recovered = 2
        summary.iconsUpdated = 1
        summary.notInstalled = 1
        summary.stage = "done"
        summary.samples = ["com.example.demo.seal.ABCDE12345"]
        let message = summary.logMessage
        #expect(message.contains("候选 3"))
        #expect(message.contains("补回 2"))
        #expect(message.contains("补图标 1"))
        #expect(message.contains("阶段 done"))
        #expect(message.contains("com.example.demo.seal.ABCDE12345"))
    }

    // MARK: - 墓碑

    @Test
    func tombstonesRoundTripAndNormaliseBundleIdentifiers() {
        let url = makeTemporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(DismissedInstalledRecordTombstones.all(fileURL: url).isEmpty)
        DismissedInstalledRecordTombstones.insert(
            ["com.example.demo.seal.ABCDE12345", "   "],
            fileURL: url
        )
        let stored = DismissedInstalledRecordTombstones.all(fileURL: url)
        // 归一化（去空白 + 小写）后才入集合 —— 判据查表用的是归一化后的键。
        #expect(stored == ["com.example.demo.seal.abcde12345"])

        // 再插一条：**累加**，不是覆盖。
        DismissedInstalledRecordTombstones.insert(
            ["com.other.app.seal.ABCDE12345"],
            fileURL: url
        )
        #expect(DismissedInstalledRecordTombstones.all(fileURL: url).count == 2)
    }

    /// 读失败必须按**空集**处理：宁可按「没删过」处理（只是多一条记录），
    /// 也不能按「全删过」处理 —— 那会让扫回静默失效。
    @Test
    func tombstonesFailOpenWhenTheFileIsUnreadable() {
        let url = makeTemporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try? Data("not json".utf8).write(to: url)
        #expect(DismissedInstalledRecordTombstones.all(fileURL: url).isEmpty)
    }

    // MARK: - 辅助

    /// ⚠️ 这里**故意传原始值**（不预先小写/大写）：`Context` 的 `init` 必须自己归一化 ——
    /// 2026-09-25 CI 实测过「文档写着已归一化、但没人强制」的后果（两条闸门静默失效）。
    private func makeContext(
        known: Set<String> = [],
        dismissed: Set<String> = [],
        teams: Set<String>
    ) -> InstalledRecordRecoveryPolicy.Context {
        InstalledRecordRecoveryPolicy.Context(
            knownBundleIdentifiers: known,
            knownTeamIdentifiers: teams,
            dismissedBundleIdentifiers: dismissed,
            sealCanonicalBundleIdentifier: "com.mjorb.seal"
        )
    }

    private func makeProfile(
        bundleID: String,
        team: String?
    ) -> DeviceProvisioningProfileSummary {
        DeviceProvisioningProfileSummary(
            bundleIdentifier: bundleID,
            teamIdentifier: team,
            uuid: UUID().uuidString,
            name: "Seal Profile",
            creationDate: Date(timeIntervalSince1970: 1_700_000_000),
            expirationDate: Date(timeIntervalSince1970: 1_700_600_000)
        )
    }

    @Test
    func recoveredRecordWithoutSourceMarkerDropsOldGuessedAccountOrCertificateCategory() throws {
        var record = try #require(InstalledRecordRecoveryPolicy.makeRecord(
            from: makeDraft(), installedOnDevice: true, accountID: UUID()
        ))
        record.capabilityValidationStatus = "使用导入的描述文件"
        InstalledRecordRecoveryPolicy.restoreSigningSource(
            on: &record, bundleIdentifier: "org.example.no-signing-source-marker", accounts: []
        )
        #expect(record.accountID == nil)
        #expect(!record.usesImportedSigningCertificate)
        #expect(record.hasUnresolvedRecoveredSigningSource)
    }

    private func makeDraft() -> InstalledRecordRecoveryPolicy.Draft {
        InstalledRecordRecoveryPolicy.Draft(
            bundleIdentifier: "com.example.demo.seal.ABCDE12345",
            originalBundleIdentifier: "com.example.demo",
            teamIdentifier: "ABCDE12345",
            profileUUID: "11111111-2222-3333-4444-555555555555",
            profileName: "Seal Profile",
            profileCreationDate: Date(timeIntervalSince1970: 1_700_000_000),
            profileExpirationDate: Date(timeIntervalSince1970: 1_700_600_000),
            displayName: "com.example.demo"
        )
    }

    private func makeTemporaryFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("seal-tombstone-test-\(UUID().uuidString).json")
    }
}

struct RecoveredProfileDateTests {
    @Test func exactInstalledProfileWinsOverExpiredEmbeddedProfile() {
        let now = Date()
        func sample(_ delta: Double, team: String = "TEST", serial: String = "00AA", id: String = "org.example.app",
                    device: String = "demo") -> DeviceProvisioningProfileSummary {
            let date = now.addingTimeInterval(delta)
            let binding = ProvisioningProfileBinding(bundleIdentifier: id, profileUUID: UUID().uuidString,
                profileName: nil, teamIdentifier: team, creationDate: now.addingTimeInterval(-100),
                expirationDate: date, certificateSerialNumbers: [serial], deviceIdentifiers: [device], entitlements: [:])
            return DeviceProvisioningProfileSummary(bundleIdentifier: id, teamIdentifier: team, uuid: binding.profileUUID,
                name: nil, creationDate: binding.creationDate, expirationDate: date, binding: binding)
        }
        func pick(_ profiles: [DeviceProvisioningProfileSummary]) -> ProvisioningProfileBinding? {
            InstalledRecordRecoveryPolicy.currentAppleIDProfile(profiles: profiles, bundleIdentifier: "org.example.app",
                team: "TEST", serial: "AA", deviceIDs: ["demo"], now: now)
        }
        let invalid = [sample(-1), sample(300, team: "OTHER"), sample(400, serial: "BB"),
                       sample(500, id: "*"), sample(600, device: "other")]
        #expect(pick(invalid) == nil)
        let current = sample(200)
        #expect(pick(invalid + [current, sample(100)]) == current.binding)
    }
}
