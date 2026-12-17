import Combine
import Foundation
// `UIDevice.current.name` 用于给配对活动填设备名（灵动岛上显示「在给谁配对」）。
import UIKit
@preconcurrency import AltSign

enum SettingsRoute: Hashable {
    case account
    case addAccount
    case certificates
    case accountDetail(UUID)
    case pairing
    /// 从设备通道失败恢复时进入设备页，并立即展示本次连接诊断。
    /// 这不是独立页面：LocalDevVPN 是设备连接的一部分。
    case pairingDiagnostic
    /// 首次设置最后一步：进入「使用指南」完成阅读与快捷指令添加。
    case guide
    case storage
    case location
}

/// 自管理状态的展示模型：View 只读这里，不自己猜状态。
struct SelfManagementPresentation: Equatable, Sendable {
    let state: SelfManagementState
    let title: String
    let detail: String
    let allowsInstall: Bool
    let showsComputerRecovery: Bool

    var isVisible: Bool {
        switch state {
        case .selfManaged, .awaitingReplacementConfirmation: false
        default: true
        }
    }

    init(_ state: SelfManagementState) {
        self.state = state
        let values: (String, String, Bool, Bool)
        switch state {
        case .externalBootstrap:
            values =
                ("请先续签一次 Seal", "首次安装 Seal，请先到「已安装」中点击 Seal，续签一次。", true, false)
        case .preparingLocalIdentity:
            values =
                ("正在准备本机签名身份", "请保持 Seal 在前台。", false, false)
        case .localIdentityReady:
            values =
                ("本机身份已就绪", "现在可以提交覆盖安装。", true, false)
        case .awaitingReplacementConfirmation:
            values =
                ("已提交安装，等待重新打开 Seal 确认", "请上滑回到主屏幕，等 iOS 用新版完成替换，再重新打开 Seal。本页会自动确认安装结果。", false, false)
        case .selfManaged:
            values =
                ("Seal 已由本机管理", "后续续签复用本机证书。", true, false)
        case .recoveryRequired:
            values =
                ("需要用电脑覆盖安装恢复", "不要卸载 Seal。", false, true)
        }
        title = values.0
        detail = values.1
        allowsInstall = values.2
        showsComputerRecovery = values.3
    }
}

/// 证书行标签的固定含义。
enum CertificateRoleLabel: Equatable, Sendable {
    case currentSealSigner       // 当前 Seal 实际使用
    case locallyUsable           // 本机持有匹配私钥
    case associatedOnThisDevice  // 只统计本机已安装 App
    case associationUnknown      // 无法确认

    var title: String {
        switch self {
        case .currentSealSigner: return "当前 Seal 实际使用"
        case .locallyUsable: return "本机可用于签名"
        case .associatedOnThisDevice: return "本机已安装 App 在用"
        case .associationUnknown: return "关联状态无法确认"
        }
    }
}

/// 自管理状态解析：真实身份 + 未结算事务 + 签名者是否持有本机私钥。
/// 事务在进行中时优先展示事务状态；身份读不出来一律按需要恢复处理。
enum SelfManagementStateResolver {
    static func resolve(
        identity: InstalledIdentity?,
        pendingTransaction: SelfReplacementTransaction?,
        signerHasLocalPrivateKey: Bool
    ) -> SelfManagementState {
        guard let identity, identity.canSafelyIdentifySigners,
              let signer = identity.mainTarget?.signerSerialNumber,
              SigningCertificateSelectionPolicy.normalizedSerialNumber(signer).isEmpty == false
        else {
            return .recoveryRequired
        }
        if let pendingTransaction {
            switch pendingTransaction.phase {
            case .prepared:
                return .localIdentityReady
            case .submitting, .awaitingReplacementConfirmation, .installedOldIdentity, .settling:
                return .awaitingReplacementConfirmation
            case .recoveryRequired:
                return .recoveryRequired
            case .confirmed:
                // loadPending 不会返回已确认事务；防御分支按无事务处理。
                break
            }
        }
        return SelfSigningBootstrapPolicy.requiresFullResign(
            isSeal: true,
            signerSerialNumber: signer,
            signerHasLocalPrivateKey: signerHasLocalPrivateKey
        ) ? .externalBootstrap : .selfManaged
    }
}

@MainActor
final class SettingsViewModel: ObservableObject {
    struct PendingTeamSelection: Identifiable {
        let id = UUID()
        let authenticated: AuthenticatedAppleAccount

        var teams: [AppleTeamRecord] { authenticated.teams }
    }

    enum AccountPhase: Equatable {
        case idle
        case authenticating
    }

    enum DiagnosticState: Equatable {
        case idle
        case running
        case ready(deviceIdentifier: String)
        case failed(ImportFailure)
    }

    enum PhoneTunnelStatus: Equatable {
        case unchecked
        case checking
        case ready
        case verificationFailed
        case deviceUnreachable
        case unavailable

        static var afterFailedProbe: Self {
            DeviceTunnelLink.isInterfacePresent ? .deviceUnreachable : .unavailable
        }

        var needsConnectionCheck: Bool {
            self == .deviceUnreachable || self == .unavailable || self == .verificationFailed
        }
    }

    enum PhonePairingState: Equatable {
        case idle
        case preparing
        case requestingLocalNetwork
        case waitingForSystemConfirmation
        case showingCode(String)
        case savingCredentials
        case waitingForLocalDevVPN
        case completed
        case failed(ImportFailure)
    }

    enum SavedDeviceConnectionCheck {
        case deferred
        case verified
        case retryableFailure
        case terminalFailure
    }

    @Published private(set) var accounts: [AppleAccountRecord] = []
    @Published private(set) var activeAccountID: UUID?
    @Published private(set) var fullAccountEmails: [UUID: String] = [:]
    @Published private(set) var appIconData: [UUID: Data] = [:]
    @Published private(set) var pairingRecord: PairingRecord?
    @Published private(set) var accountPhase: AccountPhase = .idle
    @Published private(set) var diagnosticState: DiagnosticState = .idle
    @Published private(set) var isWaitingForManualConnectionCheck = false
    @Published private(set) var isImportingPairingFile = false
    @Published private(set) var phonePairingState: PhonePairingState = .idle
    @Published private(set) var phonePairingConnectionRevision = 0
    private var pairingCredentialsRevision = 0 {
        didSet {
            if foregroundDeviceConnection != nil { foregroundDeviceConnection = nil }
        }
    }
    // Foreground connection sampling is shared with the device page.
    @Published private(set) var foregroundDeviceConnection: VerifiedDeviceConnection?
    @Published private(set) var phoneTunnelStatus: PhoneTunnelStatus = .unchecked
    @Published private(set) var isCancellingPhonePairing = false
    @Published private(set) var installDiagnostics: InstallChannelDiagnostics = .empty
    @Published private(set) var signingHistory: [SigningHistoryRecord] = []
    @Published private(set) var signingHistoryIconData: [UUID: Data] = [:]
    @Published private(set) var certificateInventories: [UUID: ApplePortalInventory] = [:]
    @Published private(set) var certificateInventoryLoadingIDs: Set<UUID> = []
    @Published private(set) var certificateInventoryFailures: [UUID: ImportFailure] = [:]
    @Published private(set) var certificateHealthStatuses: [UUID: CertificateHealthStatus] = [:]
    private var certificateOperationAccountIDs: Set<UUID> = []
    @Published private(set) var notificationsEnabled = false
    @Published private(set) var reminderHours = 24
    @Published private(set) var notificationStatus = NotificationScheduleStatus.disabled
    @Published private(set) var storageUsage: SettingsStorageUsage = .empty
    @Published private(set) var hasStorageUsageSnapshot = false
    @Published private(set) var reclaimableSignedIPACacheCount = 0
    @Published private(set) var storageMaintenanceSummary: String?
    @Published var alertFailure: ImportFailure?
    @Published var requestedRoute: SettingsRoute?
    @Published private(set) var pendingTeamSelection: PendingTeamSelection?
    @Published private(set) var selfManagement: SelfManagementPresentation =
        .init(.externalBootstrap)
    @Published private(set) var isSelfManagementLoading = true
    @Published private(set) var hasResolvedSelfManagement = false
    /// 当前运行 Seal 的真实 CMS 签名者；读不出来时为 nil（证书行据此打标签）。
    @Published private(set) var sealActualSignerSerialNumber: String?
    @Published private(set) var sealActualSignerTeam: String?
    @Published private(set) var sealSignerHasKey: Bool?
    /// 「凭据待恢复」一次性提示的节流集合（进程内）：同一账号只提示一次，
    /// 根治 `SEAL-INVENTORY-100b` 每次进证书页成对刷错误日志（见 `CredentialRecoveryPolicy`）。
    private var credentialRecoveryNotifiedAccountIDs: Set<UUID> = []
    // 本次本机读取结果，不把钥匙不可见写成账号失效。下次重读成功即可恢复。
    @Published private(set) var unavailableCredentialAccountIDs: Set<UUID> = []

    func needsAccountVerification(_ account: AppleAccountRecord) -> Bool {
        !AccountAvailabilityPolicy.isSelectable(account) || unavailableCredentialAccountIDs.contains(account.id)
    }


    private let accountRepository: (any AccountRepository)?
    private let keychain: KeychainVault?
    private let accountClient: AppleAccountClient?
    private let portalSessionService: ApplePortalSigningService?
    let locationSimulation: LocationSimulationCoordinator?
    private let pairingStore: PairingStore?
    private let installChannel: (any InstallChannel)?
    private let installedAppScanner: (any InstalledAppScanning)?
    private let appStore: (any AppStore)?
    private let fileStore: AppFileStore?
    private let logStore: SealLogStore?
    private let signingHistoryStore: SigningHistoryStore?
    private let applePortalInventoryService: ApplePortalInventoryService?
    private let applePortalCertificateService: ApplePortalCertificateService?
    private let notificationScheduler: ExpiryNotificationScheduler?
    private let notificationPreferences: NotificationPreferences?
    private let anisetteEnvironment: (any AnisetteEnvironmentManaging)?
    private let signingPreferenceStore: SigningPreferenceStore?
    private let operationCoordinator: OperationCoordinator?
    private let maintenanceJob: AppMaintenanceJob?
    private let selfReplacementStore: SelfReplacementTransactionStore?
    private let certificateRecoveryJournal: CertificateRecoveryJournalStore?
    private var phonePairingHost: PhonePairingHost?
    private var phoneRoutePreparation: Task<Void, Never>?
    private var isStartingPhonePairing = false
    private var phonePairingLeaseRequest: Task<OperationCoordinator.Lease?, Never>?
    private var phonePairingActivityPreparation: Task<Bool, Never>?
    private var phonePairingDeliveryPreparation: Task<Void, Never>?
    private var phonePairingLease: OperationCoordinator.Lease?
    /// 把配对码镜像到灵动岛 / 锁屏。见 `PairingLiveActivityController` 的注释。
    private let pairingLiveActivity: PairingLiveActivityController
    /// 本轮是否走通知回退；仅当预创建失败或活动在出码前被系统回收时切换。
    private var pairingUsesNotifications = false
    private var isPhonePairingAutomaticCheckRunning = false
    private var isPhoneTunnelCheckRunning = false
    private let inventoryRefreshes = ApplePortalInventoryRefreshQueue()
    @Published private(set) var appIDInventoryLoadingIDs: Set<UUID> = []
    @Published private(set) var appIDInventoryFailures: [UUID: ImportFailure] = [:]
    private var hasLoaded = false
    private var lastSelfManagementDiagnostic: String?
    private var selfManagementRefreshGeneration = SettingsLoadGenerationGate()
    private var loadGeneration = SettingsLoadGenerationGate()
    private static let pairingAssistantInboxFileName = "SealPairing.mobiledevicepairing"
    private static let pairingAssistantSource = "Seal 配对助手"

    init(
        accountRepository: any AccountRepository,
        keychain: KeychainVault,
        accountClient: AppleAccountClient,
        portalSessionService: ApplePortalSigningService? = nil,
        pairingStore: PairingStore,
        installChannel: any InstallChannel,
        appStore: any AppStore,
        fileStore: AppFileStore,
        logStore: SealLogStore,
        signingHistoryStore: SigningHistoryStore,
        notificationScheduler: ExpiryNotificationScheduler,
        notificationPreferences: NotificationPreferences,
        anisetteEnvironment: any AnisetteEnvironmentManaging,
        signingPreferenceStore: SigningPreferenceStore,
        operationCoordinator: OperationCoordinator? = nil,
        maintenanceJob: AppMaintenanceJob? = nil,
        installedAppScanner: (any InstalledAppScanning)? = nil,
        selfReplacementStore: SelfReplacementTransactionStore? = nil,
        certificateRecoveryJournal: CertificateRecoveryJournalStore? = nil
    ) {
        self.accountRepository = accountRepository
        self.keychain = keychain
        self.accountClient = accountClient
        self.portalSessionService = portalSessionService
        locationSimulation = LocationSimulationCoordinator(
            pairingStore: pairingStore, installChannel: installChannel, operations: operationCoordinator, logStore: logStore
        )
        self.pairingStore = pairingStore
        self.installChannel = installChannel
        self.installedAppScanner = installedAppScanner
        self.appStore = appStore
        self.fileStore = fileStore
        self.logStore = logStore
        pairingLiveActivity = PairingLiveActivityController(logStore: logStore)
        self.signingHistoryStore = signingHistoryStore
        // 与签名链路共用同一份 Team 缓存（2026-10-22 门户提速）：设置页的证书 /
        // 库存操作不再为同一份团队列表重复发 `listTeams`。
        let sharedTeamCache = portalSessionService?.teamCache ?? PortalTeamCache()
        self.applePortalInventoryService = ApplePortalInventoryService(teamCache: sharedTeamCache)
        self.applePortalCertificateService = ApplePortalCertificateService(logStore: logStore, teamCache: sharedTeamCache)
        self.notificationScheduler = notificationScheduler
        self.notificationPreferences = notificationPreferences
        self.anisetteEnvironment = anisetteEnvironment
        self.signingPreferenceStore = signingPreferenceStore
        self.operationCoordinator = operationCoordinator
        self.maintenanceJob = maintenanceJob
        self.selfReplacementStore = selfReplacementStore
        self.certificateRecoveryJournal = certificateRecoveryJournal
        notificationsEnabled = notificationPreferences.isEnabled
        reminderHours = notificationPreferences.leadHours
        // 续签完成后刷新提醒状态，避免显示旧日期需手动开关才更新
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refreshNotificationStatusAfterRenewal),
            name: .sealRenewalCompleted,
            object: nil
        )
        if let operationCoordinator {
            SealPacketTunnelController.shared.bind(operations: operationCoordinator, location: locationSimulation)
            operationCoordinator.onSignedAppIDsChanged = { [weak self] id in
                // No loaded account yet? Its first appearance already requests a live read.
                guard let account = self?.accounts.first(where: { $0.id == id }),
                      AccountAvailabilityPolicy.isSelectable(account) else { return }
                Task { @MainActor [weak self] in
                    await self?.refreshInventory(for: account, scope: .appIDs, afterCurrent: true)
                }
            }
        }
        pairingLiveActivity.scheduleOrphanCleanup()
    }

    init(startupFailure: ImportFailure) {
        accountRepository = nil
        keychain = nil
        accountClient = nil
        portalSessionService = nil
        locationSimulation = nil
        pairingStore = nil
        installChannel = nil
        installedAppScanner = nil
        appStore = nil
        fileStore = nil
        logStore = nil
        pairingLiveActivity = PairingLiveActivityController()
        signingHistoryStore = nil
        applePortalInventoryService = nil
        applePortalCertificateService = nil
        notificationScheduler = nil
        notificationPreferences = nil
        anisetteEnvironment = nil
        signingPreferenceStore = nil
        operationCoordinator = nil
        maintenanceJob = nil
        selfReplacementStore = nil
        certificateRecoveryJournal = nil
        alertFailure = startupFailure
    }

    private init() {
        accountRepository = nil
        keychain = nil
        accountClient = nil
        portalSessionService = nil
        locationSimulation = nil
        pairingStore = nil
        installChannel = nil
        installedAppScanner = nil
        appStore = nil
        fileStore = nil
        logStore = nil
        pairingLiveActivity = PairingLiveActivityController()
        signingHistoryStore = nil
        applePortalInventoryService = nil
        applePortalCertificateService = nil
        notificationScheduler = nil
        notificationPreferences = nil
        anisetteEnvironment = nil
        signingPreferenceStore = nil
        operationCoordinator = nil
        maintenanceJob = nil
        selfReplacementStore = nil
        certificateRecoveryJournal = nil
        hasLoaded = true
    }

    var environment: EnvironmentSnapshot {
        EnvironmentSnapshot(
            accountCount: accounts.count,
            verifiedAccountCount: accounts.filter { AccountAvailabilityPolicy.isSelectable($0) }.count,
            hasPairingFile: pairingRecord != nil,
            channelIsReady: {
                guard case .ready = diagnosticState else { return false }
                return true
            }()
        )
    }

    func scanInstalledAppBundleIdentifiers(for candidates: [AppRecord]) async -> Set<String>? {
        let potentialInstalledApps = candidates.filter { $0.belongsInInstalledList && $0.isSeal == false }
        let runningSealBundleIdentifier: String? = Bundle.main.bundleIdentifier.flatMap { bundleIdentifier -> String? in
            guard let normalized = InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(bundleIdentifier) else {
                return nil
            }
            let hasMatchingSealRecord = candidates.contains { app in
                guard app.isSeal else { return false }
                return [app.mappedBundleIdentifier, app.preferredBundleIdentifier, app.originalBundleIdentifier]
                    .compactMap(InstalledAppRefreshProbePolicy.normalizedBundleIdentifier)
                    .contains(normalized)
            }
            return hasMatchingSealRecord ? normalized : nil
        }
        if potentialInstalledApps.allSatisfy({
            $0.installedAppMarkerVersion == SealInstalledAppMarker.version
        }) {
            var installedBundleIdentifiers: Set<String> = Set<String>(potentialInstalledApps.compactMap { app -> String? in
                let bundleIdentifier = app.mappedBundleIdentifier
                    ?? app.preferredBundleIdentifier
                    ?? app.originalBundleIdentifier
                guard SealInstalledAppMarker.isDeclared(for: bundleIdentifier) else { return nil }
                return InstalledAppRefreshProbePolicy.normalizedBundleIdentifier(bundleIdentifier)
            })
            if let runningSealBundleIdentifier {
                installedBundleIdentifiers.insert(runningSealBundleIdentifier)
            }
            return installedBundleIdentifiers
        }

        if let installedAppScanner,
           let controlBundleIdentifier = Bundle.main.bundleIdentifier,
           let applications = await installedAppScanner.scanUserApplications() {
            let bundleIdentifiers = Set(applications.compactMap {
                InstalledAppRefreshProbePolicy.normalizedBundleIdentifier($0.bundleIdentifier)
            })
            if InstalledAppRefreshProbePolicy.hasPositiveControl(
                controlBundleIdentifier: controlBundleIdentifier,
                installedBundleIdentifiers: Array(bundleIdentifiers)
            ) {
                var confirmedBundleIdentifiers = bundleIdentifiers
                if let runningSealBundleIdentifier {
                    confirmedBundleIdentifiers.insert(runningSealBundleIdentifier)
                }
                return confirmedBundleIdentifiers
            }
        }
        return nil
    }

    func recordIntegrityFindingPaths(_ paths: [String]) async {
        let uniquePaths = Array(Set(paths)).sorted()
        guard uniquePaths.isEmpty == false else { return }
        try? await logStore?.append(
            category: .system,
            level: .warning,
            message: "启动完整性检查发现未知动态代码，已加载路径：\(uniquePaths.joined(separator: "；"))",
            code: "SEAL-INTEGRITY-001"
        )
        await logStore?.forceMirrorToDocuments()
    }

    func load(force: Bool = false) async {
        guard force || hasLoaded == false else { return }
        guard let accountRepository, let pairingStore else { return }
        let generation = loadGeneration.issue()

        do {
            let fetchedAccounts = try await accountRepository.fetchAll()
            guard loadGeneration.accepts(generation) else { return }
            let (repairedAccounts, unavailableIDs) = try await repairLegacyAccountStatuses(fetchedAccounts)
            guard loadGeneration.accepts(generation) else { return }
            let displayedAccounts = try await refreshedAccountDisplayNames(repairedAccounts)
            guard loadGeneration.accepts(generation) else { return }

            let pairingRevision = pairingCredentialsRevision
            let pairingBeforeRead = pairingRecord
            let loadedPairing = await Self.readStoredPairing(from: pairingStore)
            guard loadGeneration.accepts(generation) else { return }

            let preferredAccountID: UUID?
            if let signingPreferenceStore {
                preferredAccountID = await signingPreferenceStore.activeAccountID()
            } else {
                preferredAccountID = nil
            }
            guard loadGeneration.accepts(generation) else { return }

            let selectableAccounts = displayedAccounts.filter { AccountAvailabilityPolicy.isSelectable($0) }
            let resolvedAccountID: UUID?
            if let preferredAccountID, displayedAccounts.contains(where: { $0.id == preferredAccountID }) {
                resolvedAccountID = preferredAccountID
            } else if let current = activeAccountID, displayedAccounts.contains(where: { $0.id == current }) {
                resolvedAccountID = current
            } else {
                resolvedAccountID = selectableAccounts.first?.id
                if preferredAccountID == nil {
                    await signingPreferenceStore?.setActiveAccountID(resolvedAccountID)
                }
            }

            // 快速显示核心数据
            let displayedIDs = Set(displayedAccounts.map(\.id))
            let emails = fullAccountEmails.filter { displayedIDs.contains($0.key) }
            if fullAccountEmails != emails { fullAccountEmails = emails }
            if unavailableCredentialAccountIDs != unavailableIDs { unavailableCredentialAccountIDs = unavailableIDs }
            if accounts != displayedAccounts { accounts = displayedAccounts }
            if phonePairingLease == nil, pairingRevision == pairingCredentialsRevision,
               pairingRecord == pairingBeforeRead, diagnosticState != .running, pairingRecord != loadedPairing {
                pairingRecord = loadedPairing
            }
            if activeAccountID != resolvedAccountID { activeAccountID = resolvedAccountID }
            // 证书页会在这里之后立即出现。缓存必须先就绪，不能排在邮箱、图标等
            // 非关键后台读取之后，否则“缓存优先”会因竞态退化为每次进入都联网同步。
            loadCertificateInventoryCache(for: displayedAccounts)
            hasLoaded = true

            // 后台加载非关键数据
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }

                if PhonePairingPresentationPolicy(majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion).showsDesktopAssistant {
                    _ = await self.importPairingAssistantInboxIfPresent()
                }
                guard await self.isCurrentLoad(generation) else { return }

                let storedApps = (try? await self.appStore?.fetchAll()) ?? []
                let appIcons = await self.loadAppIcons(for: storedApps)
                await MainActor.run {
                    guard self.loadGeneration.accepts(generation) else { return }
                    if self.appIconData != appIcons { self.appIconData = appIcons }
                }
                guard await self.isCurrentLoad(generation) else { return }

                let loadedHistory = (try? await self.signingHistoryStore?.records()) ?? []
                let historyIcons = await self.loadSigningHistoryIcons(for: loadedHistory)
                guard await self.isCurrentLoad(generation) else { return }
                await MainActor.run {
                    guard self.loadGeneration.accepts(generation) else { return }
                    if self.signingHistory != loadedHistory { self.signingHistory = loadedHistory }
                    if self.signingHistoryIconData != historyIcons { self.signingHistoryIconData = historyIcons }
                }

                var loadedNotificationsEnabled = await MainActor.run { self.notificationsEnabled }
                var loadedReminderHours = await MainActor.run { self.reminderHours }
                var loadedNotificationStatus = await MainActor.run { self.notificationStatus }
                let prefsEnabled = await MainActor.run { self.notificationPreferences?.isEnabled }
                let prefsLeadHours = await MainActor.run { self.notificationPreferences?.leadHours }
                if let prefsEnabled, let prefsLeadHours {
                    loadedNotificationsEnabled = prefsEnabled
                    loadedReminderHours = prefsLeadHours
                    if let notificationScheduler = self.notificationScheduler {
                        loadedNotificationStatus = await notificationScheduler.status(sealEnabled: loadedNotificationsEnabled)
                    }
                }
                guard await self.isCurrentLoad(generation) else { return }
                await MainActor.run {
                    guard self.loadGeneration.accepts(generation) else { return }
                    if self.notificationsEnabled != loadedNotificationsEnabled { self.notificationsEnabled = loadedNotificationsEnabled }
                    if self.reminderHours != loadedReminderHours { self.reminderHours = loadedReminderHours }
                    if self.notificationStatus != loadedNotificationStatus { self.notificationStatus = loadedNotificationStatus }
                }

            }
        } catch {
            guard loadGeneration.accepts(generation) else { return }
            alertFailure = Self.failure(
                title: "无法读取设置",
                reason: "本机保存的设置读不出来，设置项无法加载。",
                recovery: "下拉刷新页面重试",
                code: "SEAL-SET-001"
            )
        }
    }

    /// `loadGeneration` 属于主 actor；脱离主 actor 的后台读取必须在发布前重新确认代次。
    private func isCurrentLoad(_ generation: Int) -> Bool {
        loadGeneration.accepts(generation)
    }

    func performLightweightLaunchCheck() async {
        guard !isPhonePairingAutomaticCheckRunning, diagnosticState != .running,
              phonePairingLease == nil else { return }
        await refreshStoredPairing()
    }

    func purchaseDeviceIdentifier() async -> String? {
        await SealDeviceIdentity.current(channel: installChannel)
    }

    func refreshStoredPairing() async {
        guard let pairingStore else { return }
        let revision = pairingCredentialsRevision
        let previous = pairingRecord
        let stored = await Self.readStoredPairing(from: pairingStore)
        guard !Task.isCancelled, phonePairingLease == nil, revision == pairingCredentialsRevision,
              pairingRecord == previous else { return }
        pairingRecord = stored
    }

    private static func readStoredPairing(from store: PairingStore) async -> PairingRecord? {
        do {
            return try await store.current()
        } catch {
            return PairingRecord(deviceIdentifier: nil, isRemotePairing: false, validationStatus: .fileUnreadable)
        }
    }

    func recordNetworkStep(_ step: String, wifi: Bool?, cellular: Bool?, route: String? = nil) async {
        guard let logStore else { return }
        let currentRoute = if let route { route } else { await DeviceTunnelLink.foregroundRouteSnapshot().route }
        let summary = DeviceTunnelLink.networkLogSummary(wifi: wifi, cellular: cellular, route: currentRoute)
        await logStore.appendConnectionStep(step, summary: summary)
    }

    private func recordCurrentNetworkStep(_ step: String, route: String? = nil) {
        guard let logStore else { return }
        let timestamp = Date()
        Task {
            let currentRoute = if let route { route } else { await DeviceTunnelLink.foregroundRouteSnapshot().route }
            let summary = await DeviceTunnelLink.currentNetworkLogSummary(route: currentRoute)
            await logStore.appendConnectionStep(step, summary: summary, timestamp: timestamp)
        }
    }

    /// Foreground scope, shared by every tab. If an operation owns the device,
    /// retain the pending check and try after it releases the connection.
    func monitorForegroundTunnelRoute() async {
        let clock = ContinuousClock()
        var observedSignature: String?
        var loggedConnectionSignature: String?
        var loggedTunnelRoute: String?
        var observedCredentialsRevision = pairingCredentialsRevision
        var nextCheck: ContinuousClock.Instant?
        var retryDelay: Int64 = 8
        var wasVerified = false
        while !Task.isCancelled {
            let (route, signature) = await DeviceTunnelLink.foregroundRouteSnapshot()
            guard !Task.isCancelled else { return }
            let connection = await verifiedDeviceConnectionSnapshot()
            guard !Task.isCancelled else { return }
            if connection != foregroundDeviceConnection { foregroundDeviceConnection = connection }
            if signature != loggedConnectionSignature {
                let step = loggedConnectionSignature == nil ? "进入前台，记录当前连接"
                    : (route == loggedTunnelRoute ? "网络路径变化" : "回环路由变化")
                loggedConnectionSignature = signature
                loggedTunnelRoute = route
                recordCurrentNetworkStep(step, route: route)
            }
            if signature != observedSignature || pairingCredentialsRevision != observedCredentialsRevision {
                observedSignature = signature
                observedCredentialsRevision = pairingCredentialsRevision
                nextCheck = clock.now
                retryDelay = 8
                wasVerified = false
            }
            if let pairing = pairingRecord,
               pairing.validationStatus == .unverified || pairing.isPaired {
                if let connection {
                    if connection.needsRecheck {
                        nextCheck = nextCheck ?? clock.now
                    } else {
                        nextCheck = nil
                        retryDelay = 8
                    }
                    wasVerified = true
                } else if wasVerified {
                    wasVerified = false
                    nextCheck = clock.now
                }
                if let scheduledCheck = nextCheck, clock.now >= scheduledCheck,
                   operationCoordinator?.hasActiveDeviceWork != true,
                   !isPhonePairingAutomaticCheckRunning, !isWaitingForManualConnectionCheck,
                   diagnosticState != .running,
                   pairing.isPaired || !route.isEmpty {
                    // The shortcut verifies the device after the network switch. Avoid
                    // occupying its transport with a speculative online cellular probe.
                    let wifi = await DeviceTunnelLink.permitsPassiveDeviceCheck(on: signature)
                    if !wifi {
                        nextCheck = clock.now.advanced(by: .seconds(8))
                    } else if operationCoordinator?.hasActiveDeviceWork != true {
                        let result = await automaticallyCheckSavedDeviceConnection(
                            showsProgress: retryDelay == 8 && !wasVerified
                        )
                        guard !Task.isCancelled else { return }
                        switch result {
                        case .verified:
                            let refreshed = await verifiedDeviceConnectionSnapshot()
                            guard !Task.isCancelled else { return }
                            if refreshed != foregroundDeviceConnection { foregroundDeviceConnection = refreshed }
                            wasVerified = refreshed != nil
                            retryDelay = 8
                            nextCheck = wasVerified ? nil : clock.now
                        case .terminalFailure:
                            nextCheck = nil
                        case .retryableFailure:
                            nextCheck = clock.now.advanced(by: .seconds(retryDelay))
                            retryDelay = min(retryDelay * 2, 30)
                        case .deferred:
                            break
                        }
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(3), tolerance: .seconds(1)) }
            catch { return }
        }
    }

    @discardableResult
    func automaticallyCheckSavedDeviceConnection(
        prefersCellularLoopback: Bool = false,
        showsProgress: Bool = true
    ) async -> SavedDeviceConnectionCheck {
        guard !isPhonePairingAutomaticCheckRunning, !isPhoneTunnelCheckRunning,
              !isWaitingForManualConnectionCheck, !isStartingPhonePairing, phonePairingLease == nil, diagnosticState != .running,
              let pairingStore, installChannel != nil else { return .deferred }
        isPhonePairingAutomaticCheckRunning = true
        defer { isPhonePairingAutomaticCheckRunning = false }

        await refreshStoredPairing()
        guard !Task.isCancelled, !isPhoneTunnelCheckRunning, !isWaitingForManualConnectionCheck, !isImportingPairingFile,
              !isStartingPhonePairing, phonePairingLease == nil,
              diagnosticState != .running, let pairing = pairingRecord,
              pairing.validationStatus == .verified || pairing.validationStatus == .unverified else { return .deferred }

        let checksCellularLoopback = prefersCellularLoopback && pairing.isPaired
        // Use a read lease so this check cannot prevent a signing or renewal from starting.
        // A pairing import cannot replace the credentials while the connection is being verified.
        guard operationCoordinator?.hasDeviceSessionConflict != true,
              (showsProgress && !checksCellularLoopback) || operationCoordinator?.hasActiveDeviceWork != true else {
            return .deferred
        }
        let lease = operationCoordinator?.begin(.scanningDeviceInventory)
        guard operationCoordinator == nil || lease != nil else { return .deferred }
        defer { if let lease { releaseOperation(lease) } }

        let isValidatingNewCredentials = pairing.validationStatus == .unverified
        guard let credentials = try? await pairingStore.contents() else { return .deferred }
        if isValidatingNewCredentials {
            guard await firstPairingConnectionAvailable(), !Task.isCancelled else { return .deferred }
        }
        return await verifySavedDeviceConnection(pairing: pairing, credentials: credentials,
            checksCellularLoopback: checksCellularLoopback, showsProgress: showsProgress, completingPIN: false)
    }

    /// The PIN callback already owns the exclusive pairing lease. Reacquiring a
    /// scan lease here would defer our own verification until the next foreground event.
    private func verifySavedDeviceConnection(
        pairing: PairingRecord, credentials: String, checksCellularLoopback: Bool,
        showsProgress: Bool, completingPIN: Bool
    ) async -> SavedDeviceConnectionCheck {
        guard let pairingStore, let installChannel else { return .deferred }
        let isValidatingNewCredentials = pairing.validationStatus == .unverified
        let showsCheckProgress = showsProgress && !checksCellularLoopback
        let phoneIdentityOnly = PairingValidationStartPolicy.verifiesPhoneIdentity(
            completingPIN: completingPIN, unverified: isValidatingNewCredentials,
            remote: pairing.isRemotePairing,
            phonePairing: PhonePairingPresentationPolicy(
                majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            ).usesPhonePairing
        )
        let previousTunnelStatus = phoneTunnelStatus
        let previousDiagnosticState = diagnosticState
        if showsProgress { recordCurrentNetworkStep("自动检查设备连接已开始") }
        if showsCheckProgress {
            phoneTunnelStatus = .checking
            diagnosticState = .running
        }
        do {
            // Shares the actual device-identity check with installation. Healthy sessions
            // can be reused, and current routes are tried before reconnecting the tunnel.
            let identifier: String
            if phoneIdentityOnly {
                identifier = try await installChannel.verifyPhonePairing()
            } else if checksCellularLoopback {
                identifier = try await installChannel.checkExistingConnection(prefersCellularLoopback: true)
            } else {
                do {
                    identifier = try await installChannel.checkExistingConnection(prefersCellularLoopback: false)
                } catch let failure as ImportFailure where isValidatingNewCredentials
                    && DeviceChannelTransientPolicy.isTransientChannelFailure(failure) {
                    try await Task.sleep(for: .seconds(1))
                    identifier = try await installChannel.checkExistingConnection(prefersCellularLoopback: false)
                }
            }
            try Task.checkCancellation()
            pairingRecord = try await pairingStore.markValidated(
                deviceIdentifier: identifier, matchingCredentials: credentials
            )
            if !pairing.isPaired || completingPIN { phonePairingState = .completed }
            if phoneIdentityOnly && !completingPIN { markPairingPaired() }
            markPhoneConnectionVerified(identifier)
            foregroundDeviceConnection = await verifiedDeviceConnectionSnapshot()
            recordCurrentNetworkStep(checksCellularLoopback ? "蜂窝设备连接已验证" : "设备连接自动检查通过")
            return .verified
        } catch is CancellationError {
            phoneTunnelStatus = previousTunnelStatus
            diagnosticState = previousDiagnosticState
            return .deferred
        } catch {
            if completingPIN {
                // 此处仍持有配对写租约，普通刷新会跳过读取。同步可能已落盘的拒绝或不匹配状态。
                pairingRecord = await Self.readStoredPairing(from: pairingStore)
            } else {
                await refreshStoredPairing()
            }
            let failure = (error as? ImportFailure) ?? Self.localDevVPNUnavailableFailure
            if showsProgress { recordCurrentNetworkStep("设备连接自动检查未通过（\(failure.code)）") }
            if foregroundDeviceConnection != nil { foregroundDeviceConnection = nil }
            if checksCellularLoopback, pairingRecord?.isPaired == true {
                // A passive probe cannot prove the tunnel is disconnected. The actual
                // operation has its own connection recovery and device verification.
                return .retryableFailure
            }
            if isValidatingNewCredentials, Self.shouldRollbackPairing(after: failure) {
                await finishInstallChannelCheckWithFailure(
                    failure, canRestorePendingPairing: true, allowsTunnelRecovery: false,
                    logMessage: "新配对凭据的设备连接验证失败"
                )
                phonePairingState = Self.phonePairingStateAfterAutomaticCheck(
                    diagnosticState: diagnosticState,
                    isPaired: pairingRecord?.isPaired == true
                )
                if case .ready = diagnosticState { return .verified }
                return .terminalFailure
            }
            phoneTunnelStatus = failure.code == "SEAL-INSTALL-701" ? .afterFailedProbe : .verificationFailed
            diagnosticState = .failed(failure)
            phonePairingState = Self.phonePairingStateAfterAutomaticCheck(
                diagnosticState: diagnosticState,
                isPaired: pairingRecord?.isPaired == true
            )
            // A different peer on this route does not prove the saved file is wrong.
            let deviceServiceUnavailable = error is HardTimeout.TimeoutError
                || DeviceChannelTransientPolicy.isTransientChannelFailure(error)
            if deviceServiceUnavailable || failure.code == "SEAL-PAIR-212" {
                return .retryableFailure
            }
            return .terminalFailure
        }
    }

    /// 已验证的配对关系不会被临时 VPN 故障降级；通道状态由 PhoneTunnelStatus 单独呈现。
    static func phonePairingStateAfterAutomaticCheck(
        diagnosticState: DiagnosticState,
        isPaired: Bool
    ) -> PhonePairingState {
        if isPaired {
            if case .ready = diagnosticState {
                return .completed
            }
            return .idle
        }
        switch diagnosticState {
        case .ready:
            return .completed
        case let .failed(failure):
            return .failed(failure)
        case .idle, .running:
            return .waitingForLocalDevVPN
        }
    }

    var activeAccount: AppleAccountRecord? {
        guard let activeAccountID else { return nil }
        return accounts.first { $0.id == activeAccountID }
    }

    func fullEmail(for account: AppleAccountRecord) -> String {
        fullAccountEmails[account.id] ?? "Apple ID"
    }

    func selectActiveAccount(_ account: AppleAccountRecord) async {
        guard AccountAvailabilityPolicy.isSelectable(account),
              accounts.contains(where: { $0.id == account.id }) else { return }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 设置页切换账号: \(account.id.uuidString.prefix(8))")
        if activeAccountID != account.id {
            invalidateCertificateInventoryRefresh(for: activeAccountID)
        }
        activeAccountID = account.id
        await signingPreferenceStore?.setActiveAccountID(account.id)
    }

    func selectCertificate(
        serialNumber: String,
        for account: AppleAccountRecord
    ) async {
        guard let accountRepository, let keychain else { return }
        let secret: AccountSecret?
        do {
            secret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier)
        } catch {
            alertFailure = Self.failure(
                title: "证书不可用",
                reason: "这张证书在本机缺少密钥，无法使用。",
                recovery: "重新验证 Apple ID",
                code: "SEAL-CERT-206"
            )
            return
        }
        guard let inventory = certificateInventories[account.id],
              inventory.certificates.contains(where: {
                  $0.serialNumber == serialNumber && $0.hasLocalPrivateKey
              }),
              let secret,
              // 私钥判定与签名链路一致：按 serial 查 keychain 里保存的全部 P12（含历史 map），
              // 不要求它正是当前绑定的那张——选中即完成切换。
              secret.p12(for: serialNumber) != nil else {
            alertFailure = Self.failure(
                title: "证书不可用",
                reason: "这张证书在本机缺少密钥，当前签名证书没有更换。",
                recovery: "选择其他证书，或重新验证 Apple ID",
                code: "SEAL-CERT-206a"
            )
            return
        }

        var updated = account
        updated.selectedCertificateSerialNumber = serialNumber
        do {
            try await accountRepository.save(updated)
            await load(force: true)
            try? await logStore?.append(
                category: .account,
                message: "已选择签名证书，完整 Serial：\(serialNumber)"
            )
        } catch {
            alertFailure = Self.failure(
                title: "无法选择证书",
                reason: "证书选择未能保存。",
                recovery: "重新选择；如持续失败请重新验证 Apple ID",
                code: "SEAL-CERT-102"
            )
        }
    }

    func importDevelopmentCertificate(
        accountID: UUID, expectedSerial: String?, p12: Data, password: String
    ) async throws -> AppleAccountRecord {
        let unavailable = Self.failure(title: "无法导入开发证书", reason: "请重新验证当前 Apple ID。",
                                       recovery: "知道了", code: "SEAL-CERT-IMPORT-102")
        guard let keychain, let accountRepository, let applePortalCertificateService else { throw unavailable }
        guard beginCertificateOperation(for: accountID) else {
            throw operationConflictFailure(requested: .managingCertificate)
        }
        defer { endCertificateOperation(for: accountID) }
        guard let lease = await acquireOperation(.managingCertificate, accountID: accountID) else {
            throw operationConflictFailure(requested: .managingCertificate)
        }
        defer { releaseOperation(lease) }
        return try await SigningMaterialQueue.shared.withAccess(accountID) {
            guard let account = try await accountRepository.fetchAll().first(where: { $0.id == accountID }),
                  let stored = try await keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier),
                  stored.accountIdentifier == account.accountIdentifier else { throw unavailable }
            let secret = try await ensurePortalSession(account: account, secret: stored, operation: .validateAccount)
            let imported = try await applePortalCertificateService.developmentIdentity(
                account: account, secret: secret, expectedSerial: expectedSerial, p12: p12, password: password
            )
            guard let original = try await accountRepository.fetchAll().first(where: { $0.id == accountID }),
                  original.teamID == account.teamID, original.accountIdentifier == account.accountIdentifier,
                  let latest = try await keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier),
                  latest.hasSameCriticalFields(as: secret) else { throw unavailable }
            try Task.checkCancellation()
            var updated = original
            updated.selectedCertificateSerialNumber = imported.serial
            updated.certificateSerialNumber = imported.serial
            invalidateCertificateInventoryRefresh(for: accountID)
            do {
                try await keychain.save(imported.secret, for: accountID)
                guard let check = try await keychain.load(accountID: accountID, accountIdentifier: account.accountIdentifier),
                      check.hasSameCriticalFields(as: imported.secret) else { throw unavailable }
                try await accountRepository.save(updated)
            } catch {
                // Import never owns the remote certificate. Roll back local writes only.
                do {
                    try await keychain.save(latest, for: accountID)
                    try await accountRepository.save(original)
                } catch {
                    throw Self.failure(title: "请检查本机证书", reason: "本机资料未能完整恢复，请重新打开签名证书页核对。",
                                       recovery: "知道了", code: "SEAL-CERT-IMPORT-104")
                }
                throw Self.failure(title: "无法导入开发证书", reason: "证书未能保存，请稍后重试。",
                                   recovery: "知道了", code: "SEAL-CERT-IMPORT-103")
            }
            await portalSessionService?.invalidateCertificatesCache(forTeamIdentifier: account.teamID)
            invalidateCertificateInventoryRefresh(for: accountID)
            replaceDisplayedAccount(updated)
            certificateInventoryFailures[accountID] = nil
            let inventory = publishInventory(imported.inventory, scope: .certificates)
            certificateHealthStatuses[accountID] = await makeCertificateHealthStatus(
                account: updated, secret: imported.secret, inventory: inventory
            )
            await refreshSelfManagementState()
            await SealAppEnvironment.container?.appsViewModel.didImportDevelopmentCertificate(updated, secret: imported.secret)
            try? await logStore?.append(category: .account, message: "开发证书已导入并通过本机回读校验")
            return updated
        }
    }

    func createLocalCertificate(for account: AppleAccountRecord) async {
        guard let keychain,
              let accountRepository,
              let applePortalCertificateService else { return }
        guard beginCertificateOperation(for: account.id) else { return }
        defer { endCertificateOperation(for: account.id) }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 创建本地证书: 账号 \(account.id.uuidString.prefix(8))")
        guard let operationLease = await acquireOperation(.managingCertificate, accountID: account.id) else {
            alertFailure = operationConflictFailure(requested: .managingCertificate)
            return
        }
        defer { releaseOperation(operationLease) }

        do {
            guard let storedSecret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else {
                await persistVerificationFailure(.localCredentialsMissing, for: account)
                throw Self.failure(
                    title: "无法创建证书",
                    reason: "本机没有当前 Apple ID 的登录凭据。",
                    recovery: "重新验证 Apple ID",
                    code: "SEAL-AUTH-105b"
                )
            }
            let originalSecret = try await ensurePortalSession(
                account: account,
                secret: storedSecret,
                operation: .validateAccount
            )

            let material = try await applePortalCertificateService.createLocalCertificate(
                account: account,
                secret: originalSecret
            )
            try await persistCreatedCertificate(
                material,
                originalSecret: originalSecret,
                originalAccount: account,
                keychain: keychain,
                accountRepository: accountRepository,
                certificateService: applePortalCertificateService
            )
            await load(force: true)
            await refreshCertificateInventory(for: account, force: true)
            try? await logStore?.append(
                category: .account,
                message: "已创建并保存本机签名证书。完整 Serial：\(material.serialNumber)"
            )
        } catch let failure as ImportFailure {
            alertFailure = failure
        } catch {
            alertFailure = Self.failure(
                title: "创建签名证书失败",
                reason: "Apple 未返回签名证书，可能网络不稳定或 Apple 服务异常。",
                recovery: "检查网络后重新创建",
                code: "SEAL-CERT-211"
            )
        }
    }

    private func persistCertificateRecovery(
        serialNumbers: [String],
        accountID: UUID
    ) async -> Bool {
        guard let certificateRecoveryJournal else { return true }
        do {
            try await certificateRecoveryJournal.record(
                accountID: accountID,
                revokedSerialNumbers: serialNumbers
            )
            try? await logStore?.append(
                category: .renewal,
                level: .warning,
                message: "证书撤销后的应用恢复任务已保存：账号 \(accountID.uuidString.prefix(8))，涉及 \(serialNumbers.count) 张证书",
                code: "SEAL-CERT-240"
            )
            await logStore?.flush()
            return true
        } catch {
            try? await logStore?.append(
                category: .renewal,
                level: .error,
                message: "证书已撤销，但受影响应用的恢复记录未能持久保存：\(ErrorDiagnosticFormatter.diagnostic(for: error))",
                code: "SEAL-CERT-240a"
            )
            await logStore?.flush()
            return false
        }
    }

    func revokeCertificate(
        serialNumber: String,
        for account: AppleAccountRecord
    ) async {
        guard let keychain,
              let accountRepository,
              let applePortalCertificateService else { return }
        guard beginCertificateOperation(for: account.id) else { return }
        defer { endCertificateOperation(for: account.id) }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 撤销证书: 序列号 \(serialNumber.prefix(8))…, 账号 \(account.id.uuidString.prefix(8))")
        guard let operationLease = await acquireOperation(.managingCertificate, accountID: account.id) else {
            alertFailure = operationConflictFailure(requested: .managingCertificate)
            return
        }
        defer { releaseOperation(operationLease) }

        var remoteRevocationConfirmed = false
        var recoveryJournalSaved = true
        do {
            guard let storedSecret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else {
                await persistVerificationFailure(.localCredentialsMissing, for: account)
                throw Self.failure(
                    title: "无法撤销证书",
                    reason: "本机没有当前 Apple ID 的登录凭据。",
                    recovery: "重新验证 Apple ID",
                    code: "SEAL-AUTH-105c"
                )
            }
            let originalSecret = try await ensurePortalSession(
                account: account,
                secret: storedSecret,
                operation: .validateAccount
            )

            // 真实签名者 A 永远不可撤销：撤了当前运行的 Seal 立刻「不再可用」。
            // 身份读不出来时无法证明目标不是 A，一律拒绝（只相信真实 CMS 签名者）。
            let runningIdentity = await SelfAppMetadata.installedIdentitySnapshot()
            guard runningIdentity?.canSafelyIdentifySigners == true,
                  let sealActualSigner = runningIdentity?.mainTarget?.signerSerialNumber else {
                throw Self.failure(
                    title: "无法撤销证书",
                    reason: "无法确认当前 Seal 实际使用的证书，为安全起见已停止撤销。",
                    recovery: "重启 Seal 后重新撤销",
                    code: "SEAL-CERT-230"
                )
            }
            if CertificateRevocationImpact.isActualSealSigner(
                serialNumber: serialNumber,
                actualSealSignerSerialNumber: sealActualSigner
            ) {
                throw Self.failure(
                    title: "不能撤销这张证书",
                    reason: "这张证书正在给当前运行的 Seal 签名，撤销后 Seal 会立即无法打开。",
                    recovery: "如需更换签名身份，请用电脑按相同的包名重新签名安装 Seal",
                    code: "SEAL-CERT-230a"
                )
            }

            try await applePortalCertificateService.revokeCertificate(
                serialNumber: serialNumber,
                account: account,
                secret: originalSecret
            )
            remoteRevocationConfirmed = true
            recoveryJournalSaved = await persistCertificateRecovery(
                serialNumbers: [serialNumber],
                accountID: account.id
            )
            dismissCertificate(serialNumber: serialNumber, accountID: account.id, persistent: true)

            // 真实永久删除：撤销成功后，本机 keychain 中该序列号的 P12 材料一并移除
            // （含非本机在用的孤儿证书）；账号记录若正绑定该证书，则清空其序列号。
            var clearedSecret = originalSecret
            clearedSecret.removeStoredCertificateMaterial(serialNumber: serialNumber)
            try await keychain.save(clearedSecret, for: account.id)

            var clearedAccount = account
            // 本机证书的认定与证书健康口径同源（selected ?? certificate ?? secret，
            // 见 makeCertificateHealthStatus）：`isLocalCertificate` 本体只读
            // account.certificateSerialNumber，切换过证书时实际在用的序列号在
            // selected 里（或只在 secret 里），只喂记录字段会漏清已撤销证书的
            // 绑定。这里只换喂入的取源：归一化比对与空值守卫仍走
            // isLocalCertificate 本体，判定语义其余部分不变。
            var localCertificateSource = account
            localCertificateSource.certificateSerialNumber = account.selectedCertificateSerialNumber
                ?? account.certificateSerialNumber
                ?? originalSecret.certificateSerialNumber
            if CertificateRevocationImpact.isLocalCertificate(serialNumber: serialNumber, account: localCertificateSource) {
                clearedAccount.certificateSerialNumber = nil
                clearedAccount.selectedCertificateSerialNumber = nil
            }
            try await accountRepository.save(clearedAccount)
            replaceDisplayedAccount(clearedAccount)

            certificateHealthStatuses[account.id] = await localCertificateHealthStatus(
                account: clearedAccount,
                portalState: .unknown
            )

            try? await logStore?.append(
                category: .account,
                message: "用户已明确撤销证书。完整 Serial：\(serialNumber)"
            )
            await load(force: true)
            // 撤销后不立即从 Portal 回读清单：Apple 侧撤销有传播延迟，立即拉会把刚删掉的
            // 证书又带回来。本地已用 dismissCertificate(persistent:true) 同步移除并持久化，
            // 用户下拉刷新时过滤掉，不会重现。
            if recoveryJournalSaved == false {
                alertFailure = Self.failure(
                    title: "证书已撤销，恢复记录未保存",
                    reason: "Apple 已撤销证书，但 Seal 未能保存受影响应用的恢复记录。",
                    recovery: "检查设备存储空间后，重新签名受影响的应用",
                    code: "SEAL-CERT-240a"
                )
            }
        } catch let failure as ImportFailure {
            await load(force: true)
            // 撤销失败不立即回读：失败时证书状态未变，回读只会把原样带回来。
            // 用户手动下拉刷新时再对账。
            alertFailure = remoteRevocationConfirmed
                ? Self.failure(
                    title: "证书已撤销，本机清理未完成",
                    reason: "Apple 已撤销证书，但 Seal 未能完成本机证书材料清理。\n\(failure.reason)",
                    recovery: "重新同步证书状态，再检查受影响的应用",
                    code: "SEAL-CERT-240b"
                )
                : failure
        } catch {
            await load(force: true)
            // 同上：撤销未确认成功时保留列表事实，用户可稍后手动同步。
            alertFailure = Self.failure(
                title: remoteRevocationConfirmed ? "证书已撤销，本机清理未完成" : "证书撤销失败",
                reason: remoteRevocationConfirmed
                    ? "Apple 已撤销证书，但 Seal 未能完成本机证书材料清理。\(error.localizedDescription)"
                    : "Apple 服务器未能撤销指定证书。可能原因：网络不稳定、或该证书已被撤销。",
                recovery: remoteRevocationConfirmed
                    ? "重新同步证书状态，再检查受影响的应用"
                    : "检查网络后重试；如持续失败请在「我的」中重新同步证书状态",
                code: remoteRevocationConfirmed ? "SEAL-CERT-240b" : "SEAL-CERT-216"
            )
        }
    }

    /// 用户确认撤销候选 C 后的接管流程：重拉远端清单、重读真实签名者 A，再撤 C；
    /// 撤完重新拉清单确认出现空位，才创建本机身份 B。B 创建失败不清除 A 的任何记录。
    func revokeCertificateAndCreateLocal(
        serialNumber: String,
        for account: AppleAccountRecord
    ) async {
        guard let keychain,
              let accountRepository,
              let applePortalCertificateService,
              let applePortalInventoryService else { return }
        guard beginCertificateOperation(for: account.id) else { return }
        defer { endCertificateOperation(for: account.id) }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 撤销证书并重建: 序列号 \(serialNumber.prefix(8))…, 账号 \(account.id.uuidString.prefix(8))")
        guard let operationLease = await acquireOperation(.managingCertificate, accountID: account.id) else {
            alertFailure = operationConflictFailure(requested: .managingCertificate)
            return
        }
        defer { releaseOperation(operationLease) }

        var remoteRevocationConfirmed = false
        var recoveryJournalSaved = true
        do {
            guard let storedSecret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else {
                await persistVerificationFailure(.localCredentialsMissing, for: account)
                throw Self.failure(
                    title: "无法更换证书",
                    reason: "本机没有当前 Apple ID 的登录凭据。",
                    recovery: "重新验证 Apple ID",
                    code: "SEAL-AUTH-105d"
                )
            }
            let originalSecret = try await ensurePortalSession(
                account: account,
                secret: storedSecret,
                operation: .validateAccount
            )

            // 用户确认后、撤销前：重新拉远端清单 + 重新读取真实签名者 A。
            // 确认与执行之间状态可能已变化，撤销不可逆，绝不复用旧快照。
            let runningIdentity = await SelfAppMetadata.installedIdentitySnapshot()
            guard runningIdentity?.canSafelyIdentifySigners == true,
                  let sealActualSigner = runningIdentity?.mainTarget?.signerSerialNumber else {
                throw Self.failure(
                    title: "无法更换证书",
                    reason: "无法确认当前 Seal 实际使用的证书，为安全起见已停止撤销。",
                    recovery: "重启 Seal 后重新撤销",
                    code: "SEAL-CERT-230"
                )
            }
            if CertificateRevocationImpact.isActualSealSigner(
                serialNumber: serialNumber,
                actualSealSignerSerialNumber: sealActualSigner
            ) {
                throw Self.failure(
                    title: "不能撤销这张证书",
                    reason: "这张证书正在给当前运行的 Seal 签名，撤销后 Seal 会立即无法打开。",
                    recovery: "如需更换签名身份，请用电脑按相同的包名重新签名安装 Seal",
                    code: "SEAL-CERT-230a"
                )
            }
            let preRevokeInventory = try await applePortalInventoryService.fetchInventory(
                account: account,
                secret: originalSecret,
                scope: .certificates
            )
            guard preRevokeInventory.certificates.contains(where: {
                SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber)
                    == SigningCertificateSelectionPolicy.normalizedSerialNumber(serialNumber)
            }) else {
                throw Self.failure(
                    title: "证书状态已变化",
                    reason: "这张证书在 Apple 那边已失效（可能刚被撤销），没有创建新证书。",
                    recovery: "重新同步证书后确认当前状态",
                    code: "SEAL-CERT-219"
                )
            }

            try await applePortalCertificateService.revokeCertificate(
                serialNumber: serialNumber,
                account: account,
                secret: originalSecret
            )
            remoteRevocationConfirmed = true
            invalidateCertificateInventoryRefresh(for: account.id)
            recoveryJournalSaved = await persistCertificateRecovery(
                serialNumbers: [serialNumber],
                accountID: account.id
            )
            dismissCertificate(serialNumber: serialNumber, accountID: account.id, persistent: true)

            // Apple 确认撤销后立即清除对应私钥，不等待 Portal 清单传播。
            var clearedSecret = originalSecret
            clearedSecret.removeStoredCertificateMaterial(serialNumber: serialNumber)
            var clearedAccount = account
            let normalizedSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(serialNumber)
            if SigningCertificateSelectionPolicy.normalizedSerialNumber(account.certificateSerialNumber ?? "")
                == normalizedSerial {
                clearedAccount.certificateSerialNumber = nil
            }
            if SigningCertificateSelectionPolicy.normalizedSerialNumber(account.selectedCertificateSerialNumber ?? "")
                == normalizedSerial {
                clearedAccount.selectedCertificateSerialNumber = nil
            }
            try await keychain.save(clearedSecret, for: account.id)
            try await accountRepository.save(clearedAccount)
            replaceDisplayedAccount(clearedAccount)

            // 撤销成功后重新拉清单确认出现空位，才创建 B；确认不了空位就不创建，
            // 避免在仍旧满员的账号上再撞一次确定性 3022/7460。
            let postRevokeInventory = try await applePortalInventoryService.fetchInventory(
                account: account,
                secret: originalSecret,
                scope: .certificates
            )
            let targetStillActive = postRevokeInventory.certificates.contains(where: {
                SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber)
                    == SigningCertificateSelectionPolicy.normalizedSerialNumber(serialNumber)
            })
            guard targetStillActive == false else {
                throw Self.failure(
                    title: "未能确认证书名额已释放",
                    reason: "撤销请求已提交，但 Apple 那边还能看到这张证书，没有创建新证书。",
                    recovery: "稍后重新同步证书再试",
                    code: "SEAL-CERT-231"
                )
            }

            let material = try await applePortalCertificateService.createLocalCertificate(
                account: clearedAccount,
                secret: clearedSecret
            )
            try await persistCreatedCertificate(
                material,
                originalSecret: clearedSecret,
                originalAccount: clearedAccount,
                keychain: keychain,
                accountRepository: accountRepository,
                certificateService: applePortalCertificateService
            )
            await load(force: true)
            if let refreshedAccount = accounts.first(where: { $0.id == account.id }) {
                await refreshCertificateInventory(for: refreshedAccount, force: true)
            }
            try? await logStore?.append(
                category: .account,
                message: "用户已更新证书 Serial：\(serialNumber) -> \(material.serialNumber)"
            )
            if recoveryJournalSaved == false {
                alertFailure = Self.failure(
                    title: "新证书已创建，恢复记录未保存",
                    reason: "旧证书已撤销且本机证书已更新，但 Seal 未能保存受影响应用的恢复记录。",
                    recovery: "检查设备存储空间后，重新签名受影响的应用",
                    code: "SEAL-CERT-240a"
                )
            }
        } catch let failure as ImportFailure {
            await load(force: true)
            await refreshCertificateInventory(for: account, force: true)
            alertFailure = remoteRevocationConfirmed
                ? Self.failure(
                    title: "旧证书已撤销，证书更新未完成",
                    reason: "Apple 已撤销旧证书；Seal 未完成后续本机证书更新。\n\(failure.reason)",
                    recovery: "重新同步证书状态后重试创建本机证书",
                    code: "SEAL-CERT-240b"
                )
                : failure
        } catch {
            await load(force: true)
            await refreshCertificateInventory(for: account, force: true)
            alertFailure = Self.failure(
                title: remoteRevocationConfirmed ? "旧证书已撤销，证书更新未完成" : "无法完成证书处理",
                reason: remoteRevocationConfirmed
                    ? "Apple 已撤销旧证书；Seal 未完成后续本机证书更新。\(error.localizedDescription)"
                    : "已按你的选择处理证书，但 Apple 或本机保存环节没有返回明确的失败原因。",
                recovery: remoteRevocationConfirmed
                    ? "重新同步证书状态后重试创建本机证书"
                    : "重新同步证书后确认当前状态",
                code: remoteRevocationConfirmed ? "SEAL-CERT-240b" : "SEAL-CERT-212"
            )
        }
    }

    /// 清理不可用证书 · 第一步：分析并给出计划（只读，不撤销任何证书）。
    /// 返回 nil 表示分析失败（已弹错误）。plan.revocable 为空时由 UI 提示「无需清理」。
    func prepareCertificateCleanup(
        for account: AppleAccountRecord,
        apps: [AppRecord]
    ) async -> CertificateCleanupPlan? {
        guard let keychain,
              let applePortalInventoryService else { return nil }
        guard beginCertificateOperation(for: account.id) else { return nil }
        defer { endCertificateOperation(for: account.id) }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 准备证书清理: 账号 \(account.id.uuidString.prefix(8))")
        guard let operationLease = await acquireOperation(.managingCertificate, accountID: account.id) else {
            alertFailure = operationConflictFailure(requested: .managingCertificate)
            return nil
        }
        defer { releaseOperation(operationLease) }

        do {
            guard let storedSecret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else {
                throw Self.failure(
                    title: "无法分析证书",
                    reason: "本机没有当前 Apple ID 的登录凭据。",
                    recovery: "重新验证 Apple ID",
                    code: "SEAL-AUTH-105g"
                )
            }
            let secret = try await ensurePortalSession(
                account: account,
                secret: storedSecret,
                operation: .validateAccount
            )
            // 撤销决策必须基于当下远端清单，不能用缓存。
            let inventory = try await applePortalInventoryService.fetchInventory(
                account: account,
                secret: secret,
                scope: .certificates
            )

            // 「本机有可用私钥」必须查 keychain 里按 serial 保存的全部 P12（含历史 map），
            // 与签名链路 secret.p12(for:) 的无感复用口径一致；只看当前绑定会把仍可复用的
            // 历史证书误判成可撤销。
            let localUsableSerials = await LocalCertificateP12Inspection.matchingSerials(
                inventory.certificates.compactMap { certificate in
                    secret.p12(for: certificate.serialNumber).map { (certificate.serialNumber, $0) }
                }
            )

            let deviceReferenced = await DeviceProfileInspector.referencedCertificateSerials(
                using: operationCoordinator,
                waitForAvailability: true
            )
            // Seal 自保护：真实签名证书永远不撤，避免手动清理把 Seal 自己变砖。
            // 只相信真实 CMS 签名者（installedIdentity），不信描述文件授权列表、不信 DB 记录。
            // 身份读不出来时无法证明任何一张证书不是 Seal 的命，计划整体阻断。
            let runningIdentity = await SelfAppMetadata.installedIdentitySnapshot()
            guard let sealTarget = runningIdentity?.mainTarget,
                  (sealTarget.status == .complete || sealTarget.status == .signerIdentified),
                  sealTarget.signerSerialNumber.isEmpty == false else {
                return CertificateCleanupPlan.blocked(reason: "无法确认当前 Seal 实际使用的证书")
            }
            let sealActualSigner = sealTarget.signerSerialNumber
            let plan = CertificateCleanupPolicy.makePlan(
                certificates: inventory.certificates,
                apps: apps,
                localUsableSerials: localUsableSerials,
                deviceReferencedSerials: deviceReferenced,
                sealActualSignerSerialNumber: sealActualSigner,
                identityConfidence: sealTarget.status
            )
            try? await logStore?.append(
                category: .account,
                message: "证书清理分析：远端 \(inventory.certificates.count) 张，可撤销 \(plan.revocable.count) 张，保留 \(plan.kept.count) 张，设备核验\(plan.deviceVerified ? "已完成" : "不可用")"
            )
            return plan
        } catch let failure as ImportFailure {
            alertFailure = failure
            return nil
        } catch {
            alertFailure = Self.failure(
                title: "无法分析证书",
                reason: "从 Apple 获取证书清单失败。",
                recovery: "检查网络后重试；如持续失败请在「我的」中重新验证 Apple ID",
                code: "SEAL-CERT-217"
            )
            return nil
        }
    }

    /// 清理不可用证书 · 第二步：执行已确认的计划 —— 先批量撤销，全部撤完再新建一张并绑定。
    /// 执行前会重拉远端清单求交集：确认后的这段时间内状态可能变化，撤销不可逆，
    /// 不复用更早的快照（与 C 包「删除前复核」同一条纪律）。
    func executeCertificateCleanup(
        _ plan: CertificateCleanupPlan,
        for account: AppleAccountRecord,
        apps: [AppRecord]
    ) async {
        guard plan.revocable.isEmpty == false,
              let keychain,
              let accountRepository,
              let applePortalCertificateService,
              let applePortalInventoryService else { return }
        guard beginCertificateOperation(for: account.id) else { return }
        defer { endCertificateOperation(for: account.id) }
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 执行证书清理: 账号 \(account.id.uuidString.prefix(8))")
        guard let operationLease = await acquireOperation(.managingCertificate, accountID: account.id) else {
            alertFailure = operationConflictFailure(requested: .managingCertificate)
            return
        }
        defer { releaseOperation(operationLease) }

        do {
            guard let storedSecret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else {
                throw Self.failure(
                    title: "无法清理证书",
                    reason: "本机没有当前 Apple ID 的登录凭据。",
                    recovery: "重新验证 Apple ID",
                    code: "SEAL-AUTH-105h"
                )
            }
            let secret = try await ensurePortalSession(
                account: account,
                secret: storedSecret,
                operation: .validateAccount
            )

            // 复核：只对「仍在最新计划的可撤销集合里」的证书执行撤销。
            let freshInventory = try await applePortalInventoryService.fetchInventory(
                account: account,
                secret: secret,
                scope: .certificates
            )
            let localUsableSerials = await LocalCertificateP12Inspection.matchingSerials(
                freshInventory.certificates.compactMap { certificate in
                    secret.p12(for: certificate.serialNumber).map { (certificate.serialNumber, $0) }
                }
            )
            // 执行时重新核验设备引用，不能用空集合冒充之前核验过的真实清单。
            // 执行撤销前必须重新读取一次真实身份：signer 读不出来，或 signer 与生成计划时
            // 相比发生了变化（这段时间内 Seal 被换签），整批撤销停止。
            let runningIdentity = await SelfAppMetadata.installedIdentitySnapshot()
            guard let sealTarget = runningIdentity?.mainTarget,
                  (sealTarget.status == .complete || sealTarget.status == .signerIdentified),
                  sealTarget.signerSerialNumber.isEmpty == false else {
                throw Self.failure(
                    title: "无法撤销证书",
                    reason: "无法确认当前 Seal 实际使用的证书，为安全起见已停止撤销，没有撤销任何证书。",
                    recovery: "重启 Seal 后重新分析再试",
                    code: "SEAL-CERT-219b"
                )
            }
            let sealActualSigner = sealTarget.signerSerialNumber
            if let planSigner = plan.sealActualSignerSerialNumber,
               SigningCertificateSelectionPolicy.normalizedSerialNumber(planSigner)
                != SigningCertificateSelectionPolicy.normalizedSerialNumber(sealActualSigner) {
                throw Self.failure(
                    title: "证书状态已变化",
                    reason: "Seal 的签名证书在确认后发生了变化，先前的清理计划已作废。未撤销任何证书。",
                    recovery: "重新分析后再试",
                    code: "SEAL-CERT-219"
                )
            }
            let freshDeviceReferenced = await DeviceProfileInspector.referencedCertificateSerials(
                using: operationCoordinator,
                waitForAvailability: true
            )
            let freshPlan = CertificateCleanupPolicy.makePlan(
                certificates: freshInventory.certificates,
                apps: apps,
                localUsableSerials: localUsableSerials,
                deviceReferencedSerials: freshDeviceReferenced,
                sealActualSignerSerialNumber: sealActualSigner,
                identityConfidence: sealTarget.status
            )
            let confirmedSerials = Set(plan.revocable.map {
                SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber)
            })
            let targets = freshPlan.revocable.filter {
                confirmedSerials.contains(
                    SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber)
                )
            }
            guard targets.isEmpty == false else {
                throw Self.failure(
                    title: "证书状态已变化",
                    reason: "重新检查后，之前选中的证书已不符合撤销条件（可能刚被某个 App 用上，或密钥已在本机恢复）。没有撤销任何证书。",
                    recovery: "重新分析后再试",
                    code: "SEAL-CERT-219"
                )
            }

            var revokedSerials: [String] = []
            var failedSerials: [String] = []
            var recoveryJournalFailures = 0
            for certificate in targets {
                do {
                    try await applePortalCertificateService.revokeCertificate(
                        serialNumber: certificate.serialNumber,
                        account: account,
                        secret: secret
                    )
                    invalidateCertificateInventoryRefresh(for: account.id)
                    revokedSerials.append(certificate.serialNumber)
                    if await persistCertificateRecovery(
                        serialNumbers: [certificate.serialNumber],
                        accountID: account.id
                    ) == false {
                        recoveryJournalFailures += 1
                    }
                    dismissCertificate(
                        serialNumber: certificate.serialNumber,
                        accountID: account.id,
                        persistent: true
                    )
                } catch {
                    // 单张失败不中断：其余候选继续撤，名额尽量释放；失败明细进最终结果。
                    failedSerials.append(certificate.serialNumber)
                    // Apple 说「找不到」= 它本来就已经不在了：持久化 dismissal，
                    // 免得 UI 一直挂着一张撤不掉的幽灵证书。
                    let errMsg = error.localizedDescription
                    if errMsg.contains("未找到要撤销的证书") || errMsg.lowercased().contains("not found") {
                        dismissCertificate(
                            serialNumber: certificate.serialNumber,
                            accountID: account.id,
                            persistent: true
                        )
                    }
                    try? await logStore?.append(
                        category: .account,
                        level: .error,
                        message: "清理撤销失败：序列号 …\(SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber).suffix(12))：\(error.localizedDescription)"
                    )
                }
            }

            // 被撤销的可能正是账号当前绑定的证书（无钥匙的旧绑定）：清掉失效绑定，
            // 让新建后的 persistCreatedCertificate 落到干净状态。
            var workingSecret = secret
            var workingAccount = account
            for serialNumber in revokedSerials {
                workingSecret.removeStoredCertificateMaterial(serialNumber: serialNumber)
            }
            let revokedSet = Set(revokedSerials.map {
                SigningCertificateSelectionPolicy.normalizedSerialNumber($0)
            })
            if let current = workingAccount.certificateSerialNumber,
               revokedSet.contains(SigningCertificateSelectionPolicy.normalizedSerialNumber(current)) {
                workingAccount.certificateSerialNumber = nil
            }
            if let selected = workingAccount.selectedCertificateSerialNumber,
               revokedSet.contains(SigningCertificateSelectionPolicy.normalizedSerialNumber(selected)) {
                workingAccount.selectedCertificateSerialNumber = nil
            }
            if revokedSerials.isEmpty == false {
                try await keychain.save(workingSecret, for: account.id)
                try await accountRepository.save(workingAccount)
            }

            do {
                let material = try await applePortalCertificateService.createLocalCertificate(
                    account: workingAccount,
                    secret: workingSecret
                )
                try await persistCreatedCertificate(
                    material,
                    originalSecret: workingSecret,
                    originalAccount: workingAccount,
                    keychain: keychain,
                    accountRepository: accountRepository,
                    certificateService: applePortalCertificateService
                )
            } catch {
                throw Self.failure(
                    title: "已撤销旧证书，但新证书创建失败",
                    reason: "已撤销 \(revokedSerials.count) 张不可用证书，但新建证书失败：\(error.localizedDescription)",
                    recovery: "检查网络后重试签名，或在证书页手动创建",
                    code: "SEAL-CERT-218"
                )
            }

            try? await logStore?.append(
                category: .account,
                message: "证书清理完成：撤销 \(revokedSerials.count) 张（失败 \(failedSerials.count)），已新建并绑定新证书"
            )
            await load(force: true)
            if let refreshedAccount = accounts.first(where: { $0.id == account.id }) {
                await refreshCertificateInventory(for: refreshedAccount, force: true)
            }

            if failedSerials.isEmpty == false || recoveryJournalFailures > 0 {
                let failureDetails = [
                    failedSerials.isEmpty ? nil : "有 \(failedSerials.count) 张旧证书撤销失败（序列号 \(failedSerials.joined(separator: "、"))），仍占用 Apple 侧名额。",
                    recoveryJournalFailures == 0 ? nil : "有 \(recoveryJournalFailures) 张已撤销证书的应用恢复记录未能保存。"
                ].compactMap { $0 }.joined(separator: " ")
                alertFailure = Self.failure(
                    title: "清理部分完成",
                    reason: "新证书已创建并绑定。\(failureDetails)",
                    recovery: recoveryJournalFailures > 0
                        ? "检查设备存储空间后，手动重新签名受影响的应用；撤销失败的证书可稍后重试"
                        : "稍后在证书列表中逐张重试撤销",
                    code: "SEAL-CERT-218a"
                )
            }
        } catch let failure as ImportFailure {
            await load(force: true)
            await refreshCertificateInventory(for: account, force: true)
            alertFailure = failure
        } catch {
            await load(force: true)
            await refreshCertificateInventory(for: account, force: true)
            alertFailure = Self.failure(
                title: "证书清理失败",
                reason: "清理过程未能完成。",
                recovery: "检查网络后重试；如持续失败请重新验证 Apple ID",
                code: "SEAL-CERT-218b"
            )
        }
    }

    private func persistCreatedCertificate(
        _ material: CreatedCertificateMaterial,
        originalSecret: AccountSecret,
        originalAccount: AppleAccountRecord,
        keychain: KeychainVault,
        accountRepository: any AccountRepository,
        certificateService: ApplePortalCertificateService
    ) async throws {
        do {
            try await keychain.save(material.updatedSecret, for: originalAccount.id)
            guard let reloaded = try await keychain.load(accountID: originalAccount.id, accountIdentifier: originalAccount.accountIdentifier),
                  reloaded.certificateSerialNumber?.caseInsensitiveCompare(material.serialNumber) == .orderedSame,
                  let p12 = reloaded.certificateP12 else {
                throw Self.failure(
                    title: "本机证书校验失败",
                    reason: "证书已由 Apple 创建，但本机重新读取时信息对不上。",
                    recovery: "重新同步证书",
                    code: "SEAL-CERT-208"
                )
            }
            let inspection = await LocalCertificateP12Inspection.inspect(
                p12,
                expectedSerial: material.serialNumber
            )
            guard inspection.isReadable, inspection.serialMatches else {
                throw Self.failure(
                    title: "本机证书校验失败",
                    reason: "证书已由 Apple 创建，但本机重新读取时信息对不上。",
                    recovery: "重新同步证书",
                    code: "SEAL-CERT-208"
                )
            }

            var updatedAccount = originalAccount
            updatedAccount.certificateSerialNumber = material.serialNumber
            updatedAccount.selectedCertificateSerialNumber = material.serialNumber
            updatedAccount.status = .verified
            updatedAccount.verificationFailureReason = nil
            updatedAccount.lastVerifiedAt = Date()
            try await accountRepository.save(updatedAccount)
            // 创建成功的本机身份已通过 Keychain 回读校验；立即更新页面快照，
            // 不让“本机接管”卡在下一轮异步 load 才从旧状态切换。
            replaceDisplayedAccount(updatedAccount)
        } catch {
            let originalError = error
            var rollbackFailures: [String] = []
            do {
                try await certificateService.revokeCertificate(
                    serialNumber: material.serialNumber,
                    account: originalAccount,
                    secret: material.updatedSecret
                )
            } catch {
                rollbackFailures.append("Apple 远程证书")
            }
            do {
                try await keychain.save(originalSecret, for: originalAccount.id)
            } catch {
                rollbackFailures.append("Keychain")
            }
            do {
                try await accountRepository.save(originalAccount)
            } catch {
                rollbackFailures.append("账号记录")
            }
            if rollbackFailures.isEmpty == false {
                throw Self.failure(
                    title: "证书后续处理未完成",
                    reason: "证书创建后的后续步骤没有全部完成（\(rollbackFailures.joined(separator: "、"))）。",
                    recovery: "重新同步证书并检查 Apple ID 状态",
                    code: "SEAL-CERT-215a"
                )
            }
            if let failure = originalError as? ImportFailure { throw failure }
            throw Self.failure(
                title: "签名证书保存失败",
                reason: "签名证书已由 Apple 创建，但保存到本机失败；Apple 那边的证书已自动删除。",
                recovery: "重新创建",
                code: "SEAL-CERT-208a"
            )
        }
    }

    private func refreshedAccountDisplayNames(
        _ storedAccounts: [AppleAccountRecord]
    ) async throws -> [AppleAccountRecord] {
        guard let keychain, let accountRepository else { return storedAccounts }
        var refreshedAccounts: [AppleAccountRecord] = []

        for var account in storedAccounts {
            var changed = false
            do {
                if let secret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) {
                    // 读取凭据时即准备前台显示值，避免账号列表先闪出星号邮箱。
                    fullAccountEmails[account.id] = secret.email
                    let readableMaskedEmail = AppleAccountClient.mask(secret.email)
                    if account.maskedEmail != readableMaskedEmail {
                        account.maskedEmail = readableMaskedEmail
                        changed = true
                    }

                    if let serial = secret.certificateSerialNumber,
                       secret.certificateP12 != nil {
                        if account.certificateSerialNumber != serial {
                            account.certificateSerialNumber = serial
                            changed = true
                        }
                        // 账号可能按 serial 存有多张证书的 P12（certificateP12BySerial）：
                        // 用户选中的证书只要本机确有私钥就保留其选择；
                        // 选中证书已无私钥（如 P12 被清理）时才回退到当前绑定。
                        let selectedSerial = account.selectedCertificateSerialNumber
                        let selectionHasKey = selectedSerial.map { secret.p12(for: $0) != nil } ?? false
                        if selectionHasKey == false, account.selectedCertificateSerialNumber != serial {
                            account.selectedCertificateSerialNumber = serial
                            changed = true
                        }
                    } else {
                        if account.certificateSerialNumber != nil {
                            account.certificateSerialNumber = nil
                            changed = true
                        }
                        if account.selectedCertificateSerialNumber != nil {
                            account.selectedCertificateSerialNumber = nil
                            changed = true
                        }
                    }
                }
            } catch {
                changed = false
            }

            if changed {
                try await accountRepository.save(account)
            }
            refreshedAccounts.append(account)
        }

        return refreshedAccounts
    }

    func localCertificatePermissions(
        serialNumber: String, teamID: String, apps: [AppRecord]
    ) async -> [ProvisioningProfileReader.Details] {
        let serial = SigningCertificateSelectionPolicy.normalizedSerialNumber(serialNumber)
        guard !serial.isEmpty else { return [] }
        let related = CertificateRevocationImpact.associatedApps(
            serialNumber: serial, apps: apps.filter { !$0.usesImportedSigningCertificate }
        )
        var archives: [URL] = []
        if let fileStore {
            for path in Set(related.compactMap(\.signedIPARelativePath)) {
                if let url = try? await fileStore.fileURL(relativePath: path) { archives.append(url) }
            }
        }
        let selfProfile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        let signedArchives = archives
        return await Task.detached(priority: .userInitiated) {
            var profiles = signedArchives.flatMap(SignedArtifactProfileReader.authorizationDetails(at:))
            if let selfProfile, let data = try? Data(contentsOf: selfProfile),
               let profile = try? ProvisioningProfileReader().details(from: data) {
                profiles.append(profile)
            }
            var seen = Set<String>()
            return profiles.filter { profile in
                guard profile.teamIdentifier == teamID,
                      profile.certificateSerialNumbers.contains(where: {
                          SigningCertificateSelectionPolicy.normalizedSerialNumber($0) == serial
                      }) else { return false }
                return profile.uuid.map { seen.insert($0.lowercased()).inserted } ?? true
            }.sorted { ($0.bundleIdentifier ?? "") < ($1.bundleIdentifier ?? "") }
        }.value
    }

    private func loadAppIcons(for apps: [AppRecord]) async -> [UUID: Data] {
        guard let fileStore else { return [:] }
        var values: [UUID: Data] = [:]
        for app in apps {
            if let data = await fileStore.iconData(for: app) {
                values[app.id] = data
            }
        }
        return AppIconDataResolver.fillingMissingInstalledIcons(
            in: apps,
            iconDataByAppID: values
        )
    }

    func signingHistory(for accountID: UUID) -> [SigningHistoryRecord] {
        signingHistory.filter { $0.accountID == accountID }
    }

    func signingHistorySummary(for accountID: UUID) -> SigningHistorySummary {
        SigningHistorySummary(records: signingHistory(for: accountID))
    }

    func certificateInventory(for accountID: UUID) -> ApplePortalInventory? {
        guard let inventory = certificateInventories[accountID],
              inventory.certificatesFetchedAt != nil || !inventory.certificates.isEmpty else { return nil }
        return inventory
    }

    func appIDInventory(for accountID: UUID) -> ApplePortalInventory? {
        guard let inventory = certificateInventories[accountID], inventory.hasAppIDInventory else { return nil }
        return inventory
    }

    func certificateInventoryFailure(for accountID: UUID) -> ImportFailure? {
        certificateInventoryFailures[accountID]
    }

    func certificateHealthStatus(for accountID: UUID) -> CertificateHealthStatus? {
        certificateHealthStatuses[accountID]
    }

    func isCertificateInventoryLoading(accountID: UUID) -> Bool {
        certificateInventoryLoadingIDs.contains(accountID)
    }

    /// 进入总览始终更新 App ID。只有证书可单独复用五分钟，下拉则两项都刷新。
    func refreshApplePortalInventories(force: Bool = false) async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 刷新证书库存: 强制=\(force)")
        let selectable = accounts.filter { AccountAvailabilityPolicy.isSelectable($0) }
        await withTaskGroup(of: Void.self) { group in
            for account in selectable {
                group.addTask { [weak self] in
                    await self?.refreshApplePortalInventory(for: account, force: force)
                }
            }
        }
    }

    private func inventoryRecoveryFailure(for account: AppleAccountRecord) -> ImportFailure {
        unavailableCredentialAccountIDs.contains(account.id)
            ? CredentialRecoveryPolicy.unavailableKeyFailure(operation: .validateAccount)
            : CredentialRecoveryPolicy.recoveryFailure(for: account)
    }

    private func refreshApplePortalInventory(for account: AppleAccountRecord, force: Bool) async {
        let reuseCertificates = !force && certificateInventoryFailures[account.id] == nil
            && certificateInventories[account.id]?.hasRecentCertificates(at: Date()) == true
        await refreshInventory(for: account, scope: reuseCertificates ? .appIDs : .all)
    }

    func refreshAppIDInventory(for account: AppleAccountRecord) async {
        await refreshInventory(for: account, scope: .appIDs)
    }

    private func refreshInventory(
        for account: AppleAccountRecord, scope: ApplePortalInventoryService.FetchScope,
        afterCurrent: Bool = false
    ) async {
        await inventoryRefreshes.refresh(accountID: account.id, scope: scope, afterCurrent: afterCurrent) {
            [weak self] requested, ticket in
            guard let self, let current = self.accounts.first(where: { $0.id == account.id }),
                  current.teamID == account.teamID else { return }
            await self.fetchInventory(
                for: current, scope: requested, ticket: ticket,
                readOnly: afterCurrent && scope == .appIDs
            )
        }
    }

    private func publishInventory(
        _ fetched: ApplePortalInventory, scope: ApplePortalInventoryService.FetchScope
    ) -> ApplePortalInventory {
        let id = fetched.accountID
        let inventory = fetched.mergingUnrequestedData(from: certificateInventories[id], scope: scope)
            .filteringDismissedCertificates()
        certificateInventories[id] = inventory
        saveCertificateInventoryCache(inventory)
        if scope.includesAppIDs {
            appIDInventoryFailures[id] = nil
            appIDInventoryLoadingIDs.remove(id)
        }
        return inventory
    }

    private func fetchInventory(
        for account: AppleAccountRecord, scope: ApplePortalInventoryService.FetchScope,
        ticket: ApplePortalInventoryRefreshGate.Ticket, readOnly: Bool
    ) async {
        guard let keychain, let applePortalInventoryService else { return }
        let id = account.id
        if unavailableCredentialAccountIDs.contains(id) || CredentialRecoveryPolicy.shouldSkipInventorySync(account) {
            let failure = inventoryRecoveryFailure(for: account)
            if scope.includesAppIDs { appIDInventoryFailures[id] = failure }
            if scope.includesCertificates { certificateInventoryFailures[id] = failure }
            return
        }
        if scope.includesAppIDs { appIDInventoryLoadingIDs.insert(id) }
        if scope.includesCertificates { certificateInventoryLoadingIDs.insert(id) }
        defer {
            if inventoryRefreshes.accepts(ticket) {
                if appIDInventoryLoadingIDs.contains(id) { appIDInventoryLoadingIDs.remove(id) }
                if scope.includesCertificates { certificateInventoryLoadingIDs.remove(id) }
            }
        }

        do {
            let stored = try await keychain.load(accountID: id, accountIdentifier: account.accountIdentifier)
            guard inventoryRefreshes.accepts(ticket) else { return }
            guard let stored else {
                guard !readOnly else {
                    appIDInventoryFailures[id] = inventoryRecoveryFailure(for: account)
                    return
                }
                await handleMissingInventoryCredential(for: account, updatesHealth: scope.includesCertificates, ticket: ticket)
                return
            }
            // Never reauthenticate or change the signing account for a post-sign quota read.
            let secret = readOnly ? stored : try await ensurePortalSession(
                account: account, secret: stored, operation: .validateAccount
            )
            guard inventoryRefreshes.accepts(ticket) else { return }
            let fetched = try await applePortalInventoryService.fetchInventory(
                account: account, secret: secret, scope: scope
            ) { @MainActor [weak self] partial in
                guard let self, self.inventoryRefreshes.accepts(ticket) else { return }
                self.inventoryRefreshes.didPublishAppIDs(ticket)
                _ = self.publishInventory(partial, scope: .appIDs)
            }
            guard inventoryRefreshes.accepts(ticket) else { return }
            // The combined read already delivered the App ID snapshot.
            let inventory = publishInventory(fetched, scope: scope == .all ? .certificates : scope)
            if scope.includesCertificates {
                certificateInventoryFailures[id] = nil
                let health = await makeCertificateHealthStatus(account: account, secret: secret, inventory: inventory)
                guard inventoryRefreshes.accepts(ticket) else { return }
                certificateHealthStatuses[id] = health
            }
            if scope.includesAppIDs {
                let available = inventory.appIDQuota?.availableQuantity.map(String.init) ?? "未提供"
                try? await logStore?.append(
                    category: .account,
                    message: "Apple App ID 已同步：当前有效 \(inventory.usedBundleIDCount) 个，可新建 \(available) 个"
                )
            } else {
                try? await logStore?.append(category: .account, message: "Apple 侧证书状态已同步")
            }
        } catch is CancellationError {
            return
        } catch {
            guard inventoryRefreshes.accepts(ticket) else { return }
            let failure: ImportFailure
            if let known = error as? ImportFailure {
                failure = known
            } else {
                let failedScope = scope == .all && !appIDInventoryLoadingIDs.contains(id)
                    ? ApplePortalInventoryService.FetchScope.certificates : scope
                switch failedScope {
                case .appIDs:
                    failure = Self.failure(title: "Apple ID 同步失败", reason: "App ID 状态同步失败。",
                                           recovery: "重新同步", code: "SEAL-INVENTORY-900")
                case .certificates:
                    failure = Self.failure(title: "Apple 侧同步失败", reason: "证书状态同步失败。",
                                           recovery: "重新同步", code: "SEAL-INVENTORY-900a")
                case .all:
                    failure = Self.failure(title: "Apple ID 同步失败", reason: "App ID 与证书状态同步失败。",
                                           recovery: "重新同步", code: "SEAL-INVENTORY-900b")
                }
            }
            // A failed certificate query must not invalidate an already delivered App ID list.
            if scope.includesAppIDs, appIDInventoryLoadingIDs.contains(id) {
                appIDInventoryFailures[id] = failure
            }
            if scope.includesCertificates {
                certificateInventoryFailures[id] = failure
                let health = await localCertificateHealthStatus(account: account, portalState: .unknown)
                guard inventoryRefreshes.accepts(ticket) else { return }
                certificateHealthStatuses[id] = health
            }
            try? await logStore?.append(category: .account, level: .error, message: failure.reason, code: failure.code)
        }
    }

    /// 汇总 Seal 自管理状态：真实签名身份 + 未结算事务 + 签名者是否持有本机私钥。
    /// 只依赖本地数据（运行包 / 事务文件 / keychain），不访问网络。
    func refreshSelfManagementState() async {
        let generation = selfManagementRefreshGeneration.issue()
        isSelfManagementLoading = true
        defer {
            if selfManagementRefreshGeneration.accepts(generation) {
                isSelfManagementLoading = false
            }
        }
        let identity = await SelfAppMetadata.installedIdentitySnapshot()
        guard selfManagementRefreshGeneration.accepts(generation) else { return }
        let signer = (identity?.canSafelyIdentifySigners == true)
            ? identity?.mainTarget?.signerSerialNumber
            : nil
        sealActualSignerTeam = signer == nil ? nil : identity?.mainTarget?.teamIdentifier
        if sealActualSignerSerialNumber != signer { sealSignerHasKey = nil }
        sealActualSignerSerialNumber = signer
        // 事务文件读不出来按「无事务」处理；身份不可读已由 resolver 兜到恢复态。
        let transaction = try? await selfReplacementStore?.loadPending()
        guard selfManagementRefreshGeneration.accepts(generation) else { return }
        var signerIsLocal = false
        if let signer, let keychain {
            // One Keychain enumeration covers both current and orphaned account UUIDs.
            // P12 parsing is CPU-heavy; keep it off MainActor so certificate presentation
            // cannot stall unrelated buttons while a self-replacement is being reconciled.
            guard let secrets = try? await keychain.loadAllSecrets() else {
                guard selfManagementRefreshGeneration.accepts(generation) else { return }
                try? await logStore?.append(category: .account, level: .warning,
                    message: "本机签名身份暂不可读，保留上次检查结果。")
                return
            }
            signerIsLocal = await Task.detached(priority: .utility) {
                LocalSigningCertificateLookup.hasMatchingPrivateKey(
                    serialNumber: signer,
                    in: secrets
                ) { secret, serial in
                    SigningCertificateMaterialPolicy.availableCertificate(
                        secret: secret,
                        serialNumber: serial
                    ) != nil
                }
            }.value
        }
        guard selfManagementRefreshGeneration.accepts(generation) else { return }
        sealSignerHasKey = signer == nil ? nil : signerIsLocal
        let resolvedState = SelfManagementStateResolver.resolve(
            identity: identity,
            pendingTransaction: transaction,
            signerHasLocalPrivateKey: signerIsLocal
        )
        selfManagement = SelfManagementPresentation(resolvedState)
        if !hasResolvedSelfManagement { hasResolvedSelfManagement = true }
        let diagnostic = "自管理状态：\(resolvedState.rawValue)，实际签名者：\(signer ?? "未知")，有本机私钥：\(signerIsLocal)，待确认事务：\(transaction != nil)"
        if diagnostic != lastSelfManagementDiagnostic {
            lastSelfManagementDiagnostic = diagnostic
            try? await logStore?.append(
                category: .account,
                message: diagnostic,
                code: "SEAL-SELF-130"
            )
        }
    }

    func refreshCertificateInventory(
        for account: AppleAccountRecord, force: Bool = true
    ) async {
        if !force, certificateInventoryFailures[account.id] == nil,
           certificateInventories[account.id]?.hasRecentCertificates(at: Date()) == true { return }
        await refreshInventory(for: account, scope: .certificates, afterCurrent: force)
    }

    /// 库存同步发现凭据真缺失（钥匙串主存 + 保险库都 miss）时的统一出口。
    ///
    /// 动作只有三件，都不产生错误级日志：
    /// 1. 账号标记「凭据待恢复」（复用 `needsVerification` + `localCredentialsMissing`，
    ///    与签名链路 `SEAL-AUTH-105a` 的标记口径一致；呈现沿用现有状态，无新枚举）；
    /// 2. 页面级失败位写待恢复提示（证书页可见，不弹窗打扰）；
    /// 3. 每个账号每进程只写一条**信息级**日志（`SEAL-KEYCHAIN-005`，只带脱敏邮箱）。
    /// 节流依据：待恢复是持久状态而非事件——首次标记已把全部信息（哪个账号、怎么办）
    /// 说清，之后每次同步再记一条不提供新信息，只会冲掉 1000 条环形缓冲里的真错误。
    /// 标记落下后，三处库存同步都由 `CredentialRecoveryPolicy.shouldSkipInventorySync`
    /// 在入口直接跳过；批量入口 `refreshApplePortalInventories` 按可选性过滤、
    /// 天然不再选中待恢复账号。恢复路径 = 用户重新验证（保存 secret 时状态回 `.verified`）。
    private func handleMissingInventoryCredential(
        for account: AppleAccountRecord,
        updatesHealth: Bool, ticket: ApplePortalInventoryRefreshGate.Ticket
    ) async {
        await persistVerificationFailure(.localCredentialsMissing, for: account)
        guard inventoryRefreshes.accepts(ticket) else { return }
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[index].status = .needsVerification
            accounts[index].verificationFailureReason = .localCredentialsMissing
        }
        appIDInventoryFailures[account.id] = CredentialRecoveryPolicy.recoveryFailure(for: account)
        certificateInventoryFailures[account.id] = CredentialRecoveryPolicy.recoveryFailure(for: account)
        if updatesHealth {
            let health = await localCertificateHealthStatus(account: account, portalState: .unknown)
            guard inventoryRefreshes.accepts(ticket) else { return }
            certificateHealthStatuses[account.id] = health
        }
        guard CredentialRecoveryPolicy.shouldEmitRecoveryNotice(
            accountID: account.id,
            alreadyNotifiedAccountIDs: credentialRecoveryNotifiedAccountIDs
        ) else { return }
        credentialRecoveryNotifiedAccountIDs.insert(account.id)
        try? await logStore?.append(
            category: .account,
            level: .info,
            message: "Apple ID 凭据待恢复（\(account.maskedEmail)）：本机与保险库均无登录凭据，库存同步已暂停，重新验证后自动恢复",
            code: "SEAL-KEYCHAIN-005"
        )
    }

    /// 立即用本机凭据 + 缓存清单刷新证书健康状态（不触发网络请求），
    /// 避免「签名完回来证书卡片长时间停留在『检查中』」。
    func refreshCertificateHealthLocally(for account: AppleAccountRecord) async {
        guard let keychain else { return }
        do {
            guard let secret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else { return }
            let status = await makeCertificateHealthStatus(
                account: account,
                secret: secret,
                inventory: certificateInventories[account.id],
                portalStateOverride: .unknown
            )
            if let status {
                certificateHealthStatuses[account.id] = status
            }
        } catch {
            // 本地读取失败不置空，保留现有（若有）健康状态。
        }
    }

    private func localCertificateHealthStatus(
        account: AppleAccountRecord,
        portalState: CertificateHealthStatus.CheckState
    ) async -> CertificateHealthStatus? {
        guard let keychain else { return nil }
        do {
            guard let secret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else {
                return nil
            }
            return await makeCertificateHealthStatus(
                account: account,
                secret: secret,
                inventory: nil,
                portalStateOverride: portalState
            )
        } catch {
            guard let serial = account.selectedCertificateSerialNumber
                    ?? account.certificateSerialNumber else {
                return nil
            }
            return CertificateHealthStatus(
                serialNumber: serial,
                portalPresence: portalState,
                p12Readable: .unknown,
                localPrivateKey: .unknown,
                keychainReadable: .invalid,
                appleIDMatch: .unknown,
                teamMatch: .unknown,
                expirationDate: nil,
                lastSignedAt: nil,
                relatedAppCount: 0,
                usableOnCurrentDeviceAppIDCount: nil
            )
        }
    }

    private func makeCertificateHealthStatus(
        account: AppleAccountRecord,
        secret: AccountSecret,
        inventory: ApplePortalInventory?,
        portalStateOverride: CertificateHealthStatus.CheckState? = nil
    ) async -> CertificateHealthStatus? {
        guard let serial = account.selectedCertificateSerialNumber
                ?? account.certificateSerialNumber
                ?? secret.certificateSerialNumber,
              serial.isEmpty == false else {
            return nil
        }

        // Inspect the selected serial's own material, including historical P12s.
        // The primary certificate can differ from the certificate being displayed.
        let selectedP12 = secret.p12(for: serial)
        let localCertificate = await LocalCertificateP12Inspection.inspect(
            selectedP12,
            expectedSerial: serial
        )
        let localSerialMatches = localCertificate.serialMatches
        let normalizedSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
        let portalCertificate = inventory?.certificates.first {
            normalizedSerial != "0" && SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber) == normalizedSerial
        }

        let portalPresence = portalStateOverride
            ?? (portalCertificate == nil ? .invalid : .valid)
        // Apple 已明确找不到这张证书时，不能再拿本机旧 P12 的 notAfter 当作有效期。
        // 否则会出现「卡片显示无效，下面却显示一个已撤销的未来日期」的误导。
        let expirationDate = portalPresence == .invalid
            ? nil
            : (portalCertificate?.expirationDate ?? localCertificate.expirationDate)

        var relatedApps: [AppRecord] = []
        if let appStore {
            do {
                relatedApps = CertificateRevocationImpact.accountAssociatedApps(
                    serialNumber: serial,
                    teamID: account.teamID,
                    apps: try await appStore.fetchAll()
                )
            } catch {
                try? await logStore?.append(
                    category: .account,
                    level: .error,
                    message: "无法读取使用当前 Serial 的应用记录",
                    code: "SEAL-CERT-HEALTH-001"
                )
            }
        }

        let usableAppIDCount = Set(relatedApps.compactMap { app -> String? in
            let signedBundleID = app.mappedBundleIdentifier ?? app.preferredBundleIdentifier ?? app.originalBundleIdentifier
            guard let deviceID = app.signedDeviceIdentifier, deviceID.isEmpty == false else { return nil }
            guard app.signingTargets.contains(where: { target in
                target.bundleIdentifier.caseInsensitiveCompare(signedBundleID) == .orderedSame
                    && target.teamIdentifier.caseInsensitiveCompare(account.teamID) == .orderedSame
                    && target.profileExpirationDate > Date()
                    && target.deviceIdentifiers.contains(where: { $0.caseInsensitiveCompare(deviceID) == .orderedSame })
                    && target.certificateSerialNumbers.contains(where: { SigningCertificateSelectionPolicy.normalizedSerialNumber($0) == normalizedSerial })
            }) else { return nil }
            return signedBundleID.lowercased()
        }).count

        return CertificateHealthStatus(
            serialNumber: serial,
            portalPresence: portalPresence,
            p12Readable: localCertificate.isReadable ? .valid : .invalid,
            localPrivateKey: localCertificate.hasPrivateKey
                && localSerialMatches ? .valid : .invalid,
            keychainReadable: .valid,
            appleIDMatch: secret.accountIdentifier == account.accountIdentifier ? .valid : .invalid,
            teamMatch: inventory.map { $0.teamID == account.teamID ? .valid : .invalid } ?? .unknown,
            expirationDate: expirationDate,
            lastSignedAt: relatedApps.compactMap(\AppRecord.lastSignedAt).max(),
            relatedAppCount: relatedApps.count,
            usableOnCurrentDeviceAppIDCount: usableAppIDCount,
            hasLocalCertificateMaterial: selectedP12?.isEmpty == false
        )
    }

    private func loadCertificateInventoryCache(for accounts: [AppleAccountRecord]) {
        var cached: [UUID: ApplePortalInventory] = [:]
        for account in accounts {
            guard let data = UserDefaults.standard.data(forKey: certificateInventoryCacheKey(account.id)),
                  let inventory = try? JSONDecoder().decode(ApplePortalInventory.self, from: data),
                  inventory.accountID == account.id, inventory.teamID == account.teamID else {
                continue
            }
            cached[account.id] = inventory.filteringDismissedCertificates()
        }
        let teams = Dictionary(accounts.map { ($0.id, $0.teamID) }, uniquingKeysWith: { _, last in last })
        for previous in certificateInventories.values where teams[previous.accountID] != previous.teamID {
            invalidateCertificateInventoryRefresh(for: previous.accountID)
        }
        certificateInventories = certificateInventories.filter { teams[$0.key] == $0.value.teamID }
        for (id, inventory) in cached where certificateInventories[id] == nil {
            certificateInventories[id] = inventory
        }
    }

    private func saveCertificateInventoryCache(_ inventory: ApplePortalInventory) {
        guard let data = try? JSONEncoder().encode(inventory) else { return }
        UserDefaults.standard.set(data, forKey: certificateInventoryCacheKey(inventory.accountID))
    }

    /// 撤销成功后立即从内存与缓存清单中移除该证书，UI 无需等网络回读即可同步。
    /// 从内存清单移除证书（不持久化）。调用方决定是否需要持久化。
    private func removeCertificateFromInventory(serialNumber: String, accountID: UUID) {
        invalidateCertificateInventoryRefresh(for: accountID)
        guard let inventory = certificateInventories[accountID] else { return }
        let normalized = SigningCertificateSelectionPolicy.normalizedSerialNumber(serialNumber)
        let remaining = inventory.certificates.filter {
            SigningCertificateSelectionPolicy.normalizedSerialNumber($0.serialNumber) != normalized
        }
        guard remaining.count != inventory.certificates.count else { return }
        let updated = ApplePortalInventory(
            accountID: inventory.accountID,
            teamID: inventory.teamID,
            teamName: inventory.teamName,
            appIDs: inventory.appIDs,
            certificates: remaining,
            fetchedAt: inventory.fetchedAt,
            appIDQuota: inventory.appIDQuota,
            appIDsFetchedAt: inventory.appIDsFetchedAt,
            certificatesFetchedAt: inventory.certificatesFetchedAt
        )
        certificateInventories[accountID] = updated
        saveCertificateInventoryCache(updated)
    }

    /// 证书 dismissal 统一入口。
    /// - persistent=true: 记入共享存储，下次同步时过滤，永久不显示。用于：撤销成功、用户手动隐藏。
    /// - persistent=false: 仅从内存移除，下次同步若 Apple 侧还在会回来。用于：撤销失败（用户想删但未确认）。
    func dismissCertificate(serialNumber: String, accountID: UUID, persistent: Bool) {
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 隐藏证书: \(serialNumber.prefix(8))…, 账号 \(accountID.uuidString.prefix(8)), 持久=\(persistent)") }
        if persistent {
            CertificateDismissalStore.dismiss(serialNumber: serialNumber)
        }
        removeCertificateFromInventory(serialNumber: serialNumber, accountID: accountID)
    }

    private func certificateInventoryCacheKey(_ accountID: UUID) -> String {
        "settings.applePortalInventory.\(accountID.uuidString)"
    }

    private func invalidateCertificateInventoryRefresh(for accountID: UUID?) {
        guard let accountID else { return }
        inventoryRefreshes.invalidate(accountID)
        appIDInventoryLoadingIDs.remove(accountID)
        certificateInventoryLoadingIDs.remove(accountID)
    }

    private func replaceDisplayedAccount(_ account: AppleAccountRecord) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index] = account
    }

    func clearSigningHistory(for accountID: UUID) async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 清除签名历史: 账号 \(accountID.uuidString.prefix(8))")
        guard let signingHistoryStore else { return }
        do {
            try await signingHistoryStore.clear(accountID: accountID)
            signingHistory = (try? await signingHistoryStore.records()) ?? []
            signingHistoryIconData = await loadSigningHistoryIcons(for: signingHistory)
            try? await logStore?.append(
                category: .system,
                message: "已清除 Apple ID 的签名历史"
            )
        } catch {
            alertFailure = Self.failure(
                title: "无法清除签名历史",
                reason: "本地签名历史记录不可写入。",
                recovery: "重新清除",
                code: "SEAL-HISTORY-001"
            )
        }
    }

    private func loadSigningHistoryIcons(
        for records: [SigningHistoryRecord]
    ) async -> [UUID: Data] {
        guard let fileStore else { return [:] }
        var values: [UUID: Data] = [:]
        for record in records {
            guard let path = record.iconRelativePath,
                  let data = try? await fileStore.read(relativePath: path) else {
                continue
            }
            values[record.id] = data
        }
        return values
    }

    func resetSigningEnvironment() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 重置签名环境")
        guard let anisetteEnvironment else { return }
        guard let operationLease = await acquireOperation(.managingAccount) else {
            alertFailure = operationConflictFailure(requested: .managingAccount)
            return
        }
        defer { releaseOperation(operationLease) }
        await anisetteEnvironment.resetProvisioning()
        try? await logStore?.append(
            category: .system,
            message: "Signing environment reset"
        )
    }

    func addAccount(
        email: String,
        password: String,
        replacing existingAccount: AppleAccountRecord? = nil,
        verificationBroker: VerificationCodeBroker
    ) async -> Bool {
        let sessionID = verificationBroker.sessionID
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 添加账号")
        guard !Task.isCancelled, verificationBroker.sessionID == sessionID,
              accountPhase == .idle, let accountClient else { return false }
        guard let operationLease = await acquireOperation(.managingAccount) else {
            guard !Task.isCancelled, verificationBroker.sessionID == sessionID else { return false }
            alertFailure = operationConflictFailure(requested: .managingAccount)
            return false
        }
        defer { releaseOperation(operationLease) }
        guard !Task.isCancelled, verificationBroker.sessionID == sessionID else { return false }
        let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedEmail.isEmpty == false, password.isEmpty == false else {
            alertFailure = Self.failure(
                title: "信息不完整",
                reason: "请输入 Apple ID 和密码",
                recovery: "知道了",
                code: "SEAL-AUTH-100"
            )
            return false
        }

        pendingTeamSelection = nil
        accountPhase = .authenticating
        defer { accountPhase = .idle }
        do {
            try Task.checkCancellation()
            let prompt: @MainActor @Sendable (ALTPhoneVerificationChallenge) async -> ALTPhoneVerificationChallenge.Answer = {
                guard verificationBroker.sessionID == sessionID else { return .cancelled }
                return await verificationBroker.requestAnswer(challenge: $0)
            }
            let authenticated = try await ALTPhoneVerificationChallenge.$prompt.withValue(prompt) {
                try await accountClient.authenticate(
                    email: normalizedEmail, password: password,
                    verificationCode: {
                        guard verificationBroker.sessionID == sessionID else { return nil }
                        return await verificationBroker.request()
                    }
                )
            }
            try Task.checkCancellation()

            guard authenticated.teams.isEmpty == false else {
                throw Self.failure(
                    title: "没有可用的签名团队",
                reason: "这个 Apple ID 下没有可用于签名的团队。",
                recovery: "确认这个 Apple ID 能正常登录，并已同意 Apple 开发者协议（免费账号就可以），或换一个 Apple ID",
                    code: "SEAL-AUTH-114"
                )
            }

            if let existingAccount {
                guard existingAccount.accountIdentifier == authenticated.accountIdentifier else {
                    throw Self.failure(
                        title: "Apple ID 不匹配",
                        reason: "重新验证返回的 Apple ID 与当前保存的（\(fullEmail(for: existingAccount))）不一致。",
                        recovery: "重新验证 Apple ID",
                        code: "SEAL-AUTH-108"
                    )
                }
                guard let existingTeam = authenticated.teams.first(where: { $0.id == existingAccount.teamID }) else {
                    throw Self.failure(
                        title: "原来的团队不可用",
                        reason: "重新验证后没有找到原来的团队（\(TeamNameDisplayFormatter.string(from: existingAccount.teamName)) / \(existingAccount.teamID)）。Seal 不会自动切换到其他团队。",
                        recovery: "重新验证 Apple ID",
                        code: "SEAL-AUTH-109a"
                    )
                }
                return try await persistAuthenticatedAccount(
                    authenticated,
                    team: existingTeam,
                    replacing: existingAccount
                )
            }

            if authenticated.teams.count == 1, let team = authenticated.teams.first {
                return try await persistAuthenticatedAccount(authenticated, team: team, replacing: nil)
            }

            pendingTeamSelection = PendingTeamSelection(authenticated: authenticated)
            return false
        } catch is CancellationError {
            pendingTeamSelection = nil
            return false
        } catch let failure as ImportFailure {
            guard !Task.isCancelled, verificationBroker.sessionID == sessionID else { return false }
            pendingTeamSelection = nil
            alertFailure = failure
            try? await logStore?.append(
                category: .account,
                level: .error,
                message: failure.reason,
                code: failure.code
            )
            return false
        } catch {
            guard !Task.isCancelled, verificationBroker.sessionID == sessionID else { return false }
            pendingTeamSelection = nil
            // 账号认证层已经区分了 Apple 暂时拒绝、限流、网络、双重认证及凭据错误。
            // 这里不能再把任何遗漏的 NSError 重写成“核对账号密码”，否则 -80045
            // 会在设置页被误导性地展示为用户问题。
            let failure = AppleAuthenticationFailure.make(stage: .signIn, error: error)
            alertFailure = failure
            try? await logStore?.append(
                category: .account,
                level: .error,
                message: failure.reason,
                code: failure.code
            )
            return false
        }
    }

    func completeTeamSelection(_ team: AppleTeamRecord) async -> Bool {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 完成团队选择: \(team.name)")
        guard accountPhase == .idle,
              let pending = pendingTeamSelection,
              pending.teams.contains(team) else { return false }
        guard let operationLease = await acquireOperation(.managingAccount) else {
            alertFailure = operationConflictFailure(requested: .managingAccount)
            return false
        }
        defer { releaseOperation(operationLease) }
        accountPhase = .authenticating
        defer { accountPhase = .idle }
        do {
            let result = try await persistAuthenticatedAccount(
                pending.authenticated,
                team: team,
                replacing: nil
            )
            if result { pendingTeamSelection = nil }
            return result
        } catch let failure as ImportFailure {
            alertFailure = failure
            return false
        } catch {
            alertFailure = Self.failure(
                title: "无法保存团队",
                reason: "账号信息保存失败。",
                recovery: "重新保存；如持续失败请重新验证 Apple ID",
                code: "SEAL-AUTH-110b"
            )
            return false
        }
    }

    func cancelTeamSelection() {
        Task { try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 取消团队选择") }
        pendingTeamSelection = nil
    }

    private func persistAuthenticatedAccount(
        _ authenticated: AuthenticatedAppleAccount,
        team: AppleTeamRecord,
        replacing existingAccount: AppleAccountRecord?
    ) async throws -> Bool {
        guard let accountRepository, let keychain else { return false }
        let storedAccounts = try await accountRepository.fetchAll()
        let canReplaceExisting = existingAccount.map { account in
            account.accountIdentifier == authenticated.accountIdentifier && account.teamID == team.id
        } ?? false
        let replacingAccountID = canReplaceExisting ? existingAccount?.id : nil
        let duplicateAccount = storedAccounts.first { candidate in
            if let replacingAccountID, candidate.id == replacingAccountID { return false }
            return candidate.accountIdentifier == authenticated.accountIdentifier && candidate.teamID == team.id
        }
        let baseAccount = canReplaceExisting ? existingAccount : duplicateAccount
        let baseRecord = authenticated.record(team: team, id: baseAccount?.id ?? UUID())
        let record = baseAccount.map { old in
            AppleAccountRecord(
                id: old.id,
                maskedEmail: baseRecord.maskedEmail,
                accountIdentifier: baseRecord.accountIdentifier,
                teamID: baseRecord.teamID,
                teamName: baseRecord.teamName,
                isFreeTeam: baseRecord.isFreeTeam,
                status: .verified,
                certificateSerialNumber: old.certificateSerialNumber,
                selectedCertificateSerialNumber: old.selectedCertificateSerialNumber,
                lastVerifiedAt: baseRecord.lastVerifiedAt
            )
        } ?? baseRecord

        // 先按记录 UUID 查，再按归一化登录 ID 查（0.1.52 第 7 项）：删号重加会换新 UUID，
        // 旧 secret 靠登录 ID 键接回，历史证书材料经 `preservingSigningMaterial` 一并保留。
        var previousSecret = try await keychain.loadAfterSuccessfulAuthentication(
            accountID: record.id,
            accountIdentifier: record.accountIdentifier
        )
        if previousSecret == nil {
            previousSecret = try? await keychain.load(loginID: authenticated.secret.email)
        }
        let mergedSecret = authenticated.secret.preservingSigningMaterial(from: previousSecret)
        try await keychain.save(mergedSecret, for: record.id)
        if let warning = await keychain.consumeCredentialVaultWarning() {
            try? await logStore?.append(
                category: .account,
                level: .warning,
                message: warning
            )
        }
        do {
            try await accountRepository.save(record)
        } catch {
            let originalError = error
            do {
                if let previousSecret {
                    try await keychain.save(previousSecret, for: record.id)
                } else {
                    // 回滚只解除新记录的关联，**不删 secret**（0.1.52 第 7 项「永不自动删」）：
                    // 刚存的凭据留在保险库，用户重试添加同一 Apple ID 时按登录 ID 接回。
                    try await keychain.detach(accountID: record.id)
                }
            } catch {
                throw Self.failure(
                    title: "账号保存未完成",
                    reason: "账号记录保存失败，本机保存的密码也无法恢复到修改前。",
                    recovery: "重新验证 Apple ID 后检查账号状态",
                    code: "SEAL-AUTH-DB-002"
                )
            }
            throw originalError
        }

        unavailableCredentialAccountIDs.remove(record.id)
        invalidateCertificateInventoryRefresh(for: record.id)
        certificateInventoryFailures[record.id] = nil
        appIDInventoryFailures[record.id] = nil
        certificateHealthStatuses[record.id] = nil
        await load(force: true)
        if let saved = accounts.first(where: { $0.id == record.id }) {
            // 验证成功后共用一次会话，先展示 App ID 名额，再更新证书。
            await refreshApplePortalInventory(for: saved, force: true)
            if activeAccountID == nil || existingAccount == nil && duplicateAccount == nil {
                await selectActiveAccount(saved)
            }
        }
        try? await logStore?.append(
            category: .account,
            message: duplicateAccount == nil
                ? "Apple ID 已添加（Team: \(TeamNameDisplayFormatter.string(from: team.name))）"
                : "Apple ID 已重新绑定到现有账号记录（Team: \(TeamNameDisplayFormatter.string(from: team.name))）"
        )
        // 账号（重新）验证成功的统一出口：签名被双重认证中断时（SEAL-AUTH-101a），
        // AppsViewModel 正等着这条通知自动续跑那次签名；没有待续签名时无人消费，
        // 不产生任何副作用。
        NotificationCenter.default.post(
            name: .sealAccountReverified,
            object: nil,
            userInfo: ["accountID": record.id]
        )
        return true
    }

    private func ensurePortalSession(
        account: AppleAccountRecord,
        secret: AccountSecret,
        operation: FailureOperation
    ) async throws -> AccountSecret {
        guard let portalSessionService else { return secret }
        let refreshed = try await portalSessionService.ensureCurrentSession(
            account: account,
            secret: secret,
            operation: operation
        )
        if refreshed.authToken != secret.authToken
            || refreshed.dsid != secret.dsid
            || refreshed.usesCompatibleMacIdentity != secret.usesCompatibleMacIdentity {
            guard let keychain else { return refreshed }
            try await keychain.save(refreshed, for: account.id)
            try? await logStore?.append(
                category: .account,
                message: "Apple ID 会话已更新并保存；账号记录和本机签名证书保留"
            )
        }
        if let accountRepository,
           var stored = (try? await accountRepository.fetchAll())?.first(where: { $0.id == account.id }),
           (stored.status != .verified || stored.verificationFailureReason != nil) {
            stored.status = .verified
            stored.verificationFailureReason = nil
            stored.lastVerifiedAt = Date()
            try await accountRepository.save(stored)
            if let index = accounts.firstIndex(where: { $0.id == stored.id }) {
                accounts[index] = stored
            }
        }
        return refreshed
    }

    func deleteAccount(_ account: AppleAccountRecord) async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 删除账号: \(account.id.uuidString.prefix(8))")
        guard let accountRepository, let keychain else { return }
        guard let operationLease = await acquireOperation(.managingAccount, accountID: account.id) else {
            alertFailure = operationConflictFailure(requested: .managingAccount)
            return
        }
        defer { releaseOperation(operationLease) }
        let relatedApps = (try? await appStore?.fetchAll())?
            .filter { $0.accountID == account.id } ?? []
        let storedSecret: AccountSecret?
        do {
            storedSecret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier)
        } catch {
            alertFailure = Self.failure(
                title: "无法删除 Apple ID",
                reason: "删除前无法读取本机保存的该账号密码，已中止删除以防数据丢失。",
                recovery: "重启应用后重试；仍失败请先重新验证该 Apple ID 再删除",
                code: "SEAL-AUTH-DB-003"
            )
            return
        }
        do {
            try await accountRepository.delete(id: account.id)
            invalidateCertificateInventoryRefresh(for: account.id)
            appIDInventoryFailures[account.id] = nil
            certificateInventoryFailures[account.id] = nil
            // 只解除关联、**不删 secret**（0.1.52 第 7 项「永不自动删」）：凭据留在
            // 钥匙串归一化键 + 保险库里，重新添加同一 Apple ID 时按登录 ID 自动接回。
            try await keychain.detach(accountID: account.id)
            if activeAccountID == account.id {
                activeAccountID = nil
                await signingPreferenceStore?.setActiveAccountID(nil)
            }
            await load(force: true)
            try? await logStore?.append(
                category: .account,
                message: "Apple ID 已移除；本机凭据保留在保险库，重新添加同一 Apple ID 时自动接回；关联应用保留原账号绑定，用于防止误用其他账号续签。关联应用数：\(relatedApps.count)"
            )
        } catch {
            var rollbackFailures: [String] = []
            do {
                try await accountRepository.save(account)
            } catch {
                rollbackFailures.append("账号记录")
            }
            if let storedSecret {
                do {
                    try await keychain.save(storedSecret, for: account.id)
                } catch {
                    rollbackFailures.append("Keychain")
                }
            }
            await load(force: true)
            alertFailure = Self.failure(
                title: "无法移除账号",
                reason: rollbackFailures.isEmpty
                    ? "删除 \(fullEmail(for: account)) 时本地数据未能更新，原账号已恢复。"
                    : "删除失败，且本地补偿未完整完成（\(rollbackFailures.joined(separator: "、"))）。",
                recovery: rollbackFailures.isEmpty ? "重新删除" : "重新验证 Apple ID 后检查账号状态",
                code: rollbackFailures.isEmpty ? "SEAL-AUTH-106" : "SEAL-AUTH-DB-002"
            )
        }
    }

    func email(for account: AppleAccountRecord) async -> String {
        guard let keychain else { return "" }
        return (try? await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier))?.email ?? ""
    }

    @discardableResult
    func importPairingAssistantInboxIfPresent() async -> Bool {
        guard let pairingStore else { return false }
        guard let documentsURL = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            return false
        }

        let inboxURL = documentsURL.appendingPathComponent(
            Self.pairingAssistantInboxFileName,
            isDirectory: false
        )
        guard FileManager.default.fileExists(atPath: inboxURL.path) else {
            return false
        }

        // 只有文件确实存在时才获取锁，避免无意义的互斥冲突
        guard let operationLease = await acquireOperation(.resettingPairing) else { return false }
        defer { releaseOperation(operationLease) }

        // 二次检查，防止竞态条件
        guard FileManager.default.fileExists(atPath: inboxURL.path) else {
            return false
        }

        do {
            pairingRecord = try await pairingStore.importFile(at: inboxURL)
            let keptVerification = pairingRecord?.isPaired == true
            if !keptVerification {
                await resetConnectionAfterPairingImport()
            }
            try? FileManager.default.removeItem(at: inboxURL)
            try? await logStore?.append(
                category: .pairing,
                message: keptVerification ? "配对助手导入了同一份配对文件，保留已验证状态"
                    : "\(Self.pairingAssistantSource)已自动写入配对信息，等待真实设备连接验证"
            )
            recordCurrentNetworkStep("配对助手已导入配对文件")
            return true
        } catch let failure as ImportFailure {
            try? FileManager.default.removeItem(at: inboxURL)
            alertFailure = failure
            try? await logStore?.append(
                category: .pairing,
                level: .error,
                message: "\(Self.pairingAssistantSource)写入的配对信息无法导入",
                code: failure.code
            )
            recordCurrentNetworkStep("配对助手导入失败（\(failure.code)）")
            return false
        } catch {
            try? FileManager.default.removeItem(at: inboxURL)
            alertFailure = Self.failure(
                title: "无法接收配对信息",
                reason: "Seal 配对助手已发送数据，但本机无法读取。",
                recovery: "重新配对",
                code: "SEAL-PAIR-207"
            )
            try? await logStore?.append(
                category: .pairing,
                level: .error,
                message: "\(Self.pairingAssistantSource)写入的配对信息读取失败",
                code: "SEAL-PAIR-207a"
            )
            return false
        }
    }

    /// iOS 27+ starts Remote Pairing on the phone itself. The host only creates
    /// a candidate credential; the normal channel diagnostic still decides
    /// whether it becomes the verified pairing used by install and renewal.
    func startPhonePairing(onMissingConnection: (String) -> Void) async {
        guard phonePairingHost == nil, phonePairingLease == nil, !isStartingPhonePairing else { return }
        guard PhonePairingPresentationPolicy(
            majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        ).usesPhonePairing else {
            return
        }
        guard pairingStore != nil, installChannel != nil else {
            let failure = Self.failure(
                title: "配对服务未就绪",
                reason: "Seal 的设备配对功能还没准备好。",
                recovery: "重新打开 Seal 后重试",
                code: "SEAL-PAIR-215"
            )
            phonePairingState = .failed(failure)
            alertFailure = failure
            return
        }
        let previousState = phonePairingState
        isStartingPhonePairing = true
        isCancellingPhonePairing = false
        phonePairingState = .preparing
        let leaseRequest = Task { await acquireOperation(.resettingPairing) }
        phonePairingLeaseRequest = leaseRequest
        defer {
            phonePairingLeaseRequest = nil
            isStartingPhonePairing = false
        }
        let operationLease = await leaseRequest.value
        if isCancellingPhonePairing || Task.isCancelled {
            if let operationLease { releaseOperation(operationLease) }
            handlePhonePairingEvent(.cancelled)
            return
        }
        guard let operationLease else {
            let failure = operationConflictFailure(requested: .resettingPairing)
            phonePairingState = .failed(failure)
            alertFailure = failure
            return
        }
        recordCurrentNetworkStep("开始设备配对")
        let hasWiFi = await DeviceTunnelLink.hasUsableWiFi()
        if hasWiFi && !isCancellingPhonePairing {
            await SealPacketTunnelController.shared.prepareForDeviceWork()
        }
        if isCancellingPhonePairing || Task.isCancelled {
            releaseOperation(operationLease)
            handlePhonePairingEvent(.cancelled)
            return
        }
        if let hint = Self.missingFirstPairingConditions(wifi: hasWiFi, loopback: DeviceTunnelLink.isInterfacePresent) {
            recordCurrentNetworkStep("暂不能开始配对，\(hint)")
            releaseOperation(operationLease)
            phonePairingState = previousState
            onMissingConnection(hint)
            return
        }
        phonePairingLease = operationLease
        let host = PhonePairingHost()
        phonePairingHost = host
        pairingUsesNotifications = false
        // Start listening while the previous Live Activity is being cleared.
        // Notification permission waits until Bonjour has published successfully.
        phonePairingActivityPreparation = Task {
            await pairingLiveActivity.prepare(deviceName: Self.phonePairingDeviceDisplayName)
        }
        host.start { [weak self, weak host] event in
            guard let self, let host, self.phonePairingHost === host else { return }
            self.handlePhonePairingEvent(event)
        }
    }

    private func preparePhonePairingDelivery() {
        guard phonePairingDeliveryPreparation == nil, let host = phonePairingHost else { return }
        phonePairingDeliveryPreparation = Task { [weak self, weak host] in
            guard let self, let host else { return }
            let hasLiveActivity = await phonePairingActivityPreparation?.value == true
            guard !Task.isCancelled, phonePairingHost === host, !isCancellingPhonePairing else { return }
            if !hasLiveActivity {
                let authorized = await PairingCodeNotification.requestAuthorizationIfNeeded()
                guard !Task.isCancelled, phonePairingHost === host, !isCancellingPhonePairing else { return }
                pairingUsesNotifications = authorized
            }
            switch phonePairingState {
            case .waitingForSystemConfirmation:
                if hasLiveActivity { await pairingLiveActivity.showPreparingGuide() }
            default: break
            }
            guard !Task.isCancelled, phonePairingHost === host, !isCancellingPhonePairing else { return }
            phonePairingDeliveryPreparation = nil
            // A code can arrive while an activity update or notification prompt is in flight.
            if case .showingCode(let code) = phonePairingState {
                presentPairingCode(code, notificationsAlreadyDenied: !hasLiveActivity && !pairingUsesNotifications)
            }
        }
    }

    private func cancelPhonePairingPresentationPreparation() {
        phoneRoutePreparation?.cancel()
        phoneRoutePreparation = nil
        phonePairingActivityPreparation?.cancel()
        phonePairingActivityPreparation = nil
        phonePairingDeliveryPreparation?.cancel()
        phonePairingDeliveryPreparation = nil
    }

    private func handlePhonePairingEvent(_ event: PhonePairingHost.Event) {
        let step: String = switch event {
        case .requestingLocalNetwork: "请求本地网络权限"
        case .waitingForSystemConfirmation: "等待系统确认配对"
        case .showingCode: "配对验证码已生成"
        case .completed: "已收到系统配对信息"
        case .cancelled: "设备配对已取消"
        case .timedOut: "配对超时"
        case .failed: "设备配对未完成"
        }
        recordCurrentNetworkStep(step)
        switch event {
        case .requestingLocalNetwork:
            phonePairingState = .requestingLocalNetwork
        case .waitingForSystemConfirmation:
            // The PIN callback may arrive before the publication delegate.
            switch phonePairingState {
            case .preparing, .requestingLocalNetwork:
                phonePairingState = .waitingForSystemConfirmation
                preparePhonePairingDelivery()
            default:
                break
            }
        case let .showingCode(code):
            guard phonePairingState != .showingCode(code) else { return }
            let wasWaitingForConfirmation = phonePairingState == .waitingForSystemConfirmation
            phonePairingState = .showingCode(code)
            phoneRoutePreparation?.cancel()
            phoneRoutePreparation = Task { [installChannel] in
                await installChannel?.preparePhonePairingRoute()
            }
            if wasWaitingForConfirmation && phonePairingDeliveryPreparation == nil {
                presentPairingCode(code)
            } else if phonePairingDeliveryPreparation == nil {
                preparePhonePairingDelivery()
            }
        case let .completed(fileURL):
            cancelPhonePairingPresentationPreparation()
            phonePairingHost = nil
            phonePairingState = .savingCredentials
            if pairingUsesNotifications { PairingCodeNotification.clear() }
            else { pairingLiveActivity.markVerifying() }
            // 保存并核验设备身份后才展示「配对完成」。
            // 用户此刻多半还在系统设置里、Seal 在后台：先申请一段后台执行时间，
            // 让凭证导入与灵动岛完成态提交在后台做完（岛在用户还在设置页时就展开），
            // 否则两者都要等用户切回 Seal 才执行，完成态提交时 App 已回前台，
            // 系统不再展开灵动岛，用户看不到「配对完成」。
            let backgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "Seal Pairing Completion"
            )
            Task {
                await finishPhonePairing(at: fileURL)
                await pairingLiveActivity.awaitPendingOperation()
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
            }
        case .cancelled:
            cancelPhonePairingPresentationPreparation()
            phonePairingHost = nil
            isCancellingPhonePairing = false
            phonePairingState = .idle
            finishPairingPresentation()
            releasePhonePairingLease()
        case .timedOut, .failed:
            cancelPhonePairingPresentationPreparation()
            phonePairingHost = nil
            isCancellingPhonePairing = false
            // 与完成路径同一理由：失败态提交也要在后台执行时间里送达系统。
            let backgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "Seal Pairing Completion"
            )
            markPairingFailed()
            Task {
                await pairingLiveActivity.awaitPendingOperation()
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
            }
            let failure = if case .failed(let message) = event {
                Self.phonePairingHostFailure(message: message)
            } else {
                PhonePairingPresentationPolicy.timeoutFailure
            }
            phonePairingState = .failed(failure)
            alertFailure = failure
            releasePhonePairingLease()
        }
    }

    func cancelPhonePairing() {
        guard !isCancellingPhonePairing, isStartingPhonePairing || phonePairingHost != nil else { return }
        isCancellingPhonePairing = true
        PairingCodeNotification.clear()
        phonePairingLeaseRequest?.cancel()
        cancelPhonePairingPresentationPreparation()
        phonePairingHost?.cancel()
    }

    /// 配对码到达后才显示真实六码。预创建失败或活动已被系统移除时，才回退到通知。
    private func presentPairingCode(_ code: String, notificationsAlreadyDenied: Bool = false) {
        guard let host = phonePairingHost else { return }
        Task { [weak self, weak host] in
            guard let self, let host, isCurrentPairingCode(code, host: host) else { return }
            if !pairingUsesNotifications {
                if await pairingLiveActivity.showCode(code) { return }
                guard isCurrentPairingCode(code, host: host) else { return }
                let authorized = notificationsAlreadyDenied ? false : await PairingCodeNotification.requestAuthorizationIfNeeded()
                guard isCurrentPairingCode(code, host: host) else { return }
                guard authorized else {
                    alertFailure = Self.failure(
                        title: "配对码已生成",
                        reason: "灵动岛已不可用，且 Seal 没有通知权限。配对码仍显示在设备配对页。",
                        recovery: "返回 Seal 查看配对码，再回到系统设置继续配对",
                        code: "SEAL-PAIR-218"
                    )
                    return
                }
                pairingUsesNotifications = true
            }
            await PairingCodeNotification.present(code: code)
        }
    }

    private func isCurrentPairingCode(_ code: String, host: PhonePairingHost) -> Bool {
        !Task.isCancelled && !isCancellingPhonePairing && phonePairingHost === host && phonePairingState == .showingCode(code)
    }

    /// 只有真实设备身份通过并完成凭据绑定后才通知成功。
    private func markPairingPaired() {
        if !pairingUsesNotifications { pairingLiveActivity.markPaired() }
    }

    private func presentPairingCredentialsSaved() {
        if pairingUsesNotifications {
            // 通知回退只承担「把真实六码带到系统设置上方」的职责；
            // 成功不再替换成第二条通知，避免用户收到重复的配对结果。
            PairingCodeNotification.clear()
        } else {
            pairingLiveActivity.markCredentialsSaved()
        }
    }

    private func markPairingFailed() {
        if pairingUsesNotifications {
            // 失败后清掉失效六码；用户回到 Seal 后由页面展示具体原因。
            PairingCodeNotification.clear()
        } else {
            pairingLiveActivity.markFailed()
        }
    }

    /// 收掉灵动岛活动 / 清掉通知。用户取消时调用。
    private func finishPairingPresentation() {
        pairingLiveActivity.abandon()
        PairingCodeNotification.clear()
    }

    /// 用户点回 Seal 时清掉通知；仅关闭已经成功或失败的 Live Activity。
    func handlePairingPresentationOpen() {
        pairingLiveActivity.dismissIfTerminal()
        PairingCodeNotification.clear()
    }

    /// 前台恢复时只清理已超时的活动，不打断正在进行的系统配对。
    func discardExpiredPairingPresentationIfNeeded() {
        pairingLiveActivity.discardExpiredActivityIfNeeded()
    }

    private static let phonePairingDeviceDisplayName: String =
        UIDevice.current.name.isEmpty ? "此 iPhone" : UIDevice.current.name

    private func finishPhonePairing(at fileURL: URL) async {
        let completionLease = phonePairingLease
        defer {
            try? FileManager.default.removeItem(at: fileURL)
            if phonePairingLease == completionLease { releasePhonePairingLease() }
        }
        guard let pairingStore, let installChannel else { return }
        let start = ContinuousClock.now
        do {
            let pairing = try await pairingStore.importFile(at: fileURL)
            pairingRecord = pairing
            pairingCredentialsRevision += 1
            foregroundDeviceConnection = nil
            phonePairingState = .waitingForLocalDevVPN
            phoneTunnelStatus = .checking
            diagnosticState = .running
            installDiagnostics = .empty
            await DeviceConnectionLogContext.$batchesPairingLogs.withValue(true) {
                await installChannel.resetWithDiagnosticContext()
            }
            let credentials: String
            do { credentials = try await pairingStore.contents() }
            catch {
                diagnosticState = .idle
                phoneTunnelStatus = .unchecked
                throw error
            }
            let saved = ContinuousClock.now
            let result = await verifySavedDeviceConnection(
                pairing: pairing, credentials: credentials, checksCellularLoopback: false,
                showsProgress: true, completingPIN: true
            )
            let outcome: String
            switch result {
            case .verified:
                outcome = "设备身份已验证"
                markPairingPaired()
            case .terminalFailure:
                outcome = "设备验证未通过"
                markPairingFailed()
            case .deferred, .retryableFailure:
                outcome = "等待重试"
                if diagnosticState == .running {
                    diagnosticState = .idle
                    phoneTunnelStatus = .unchecked
                }
                phonePairingState = .waitingForLocalDevVPN
                presentPairingCredentialsSaved()
            }
            let elapsed = start.duration(to: .now)
            releasePhonePairingLease()
            if case .waitingForLocalDevVPN = phonePairingState { phonePairingConnectionRevision += 1 }
            try? await logStore?.append(category: .pairing,
                message: "系统配对回调后，保存和重置耗时 \(start.duration(to: saved))，\(outcome)，总耗时 \(elapsed)")
            await pairingLiveActivity.awaitPendingOperation()
            await logStore?.flush()
        } catch let failure as ImportFailure {
            markPairingFailed()
            await pairingLiveActivity.awaitPendingOperation()
            phonePairingState = .failed(failure)
            alertFailure = failure
        } catch {
            let failure = Self.failure(
                title: "无法保存配对信息",
                reason: "系统已完成设备配对，但 Seal 无法安全保存凭据。",
                recovery: "重新配对",
                code: "SEAL-PAIR-216"
            )
            markPairingFailed()
            await pairingLiveActivity.awaitPendingOperation()
            phonePairingState = .failed(failure)
            alertFailure = failure
        }
    }

    private func releasePhonePairingLease() {
        guard let phonePairingLease else { return }
        self.phonePairingLease = nil
        releaseOperation(phonePairingLease)
    }

    private static func phonePairingHostFailure(message: String) -> ImportFailure {
        let normalized = message.lowercased()
        if message.contains("本地网络权限") || normalized.contains("permission") || normalized.contains("network") {
            return failure(
                title: "本地网络未就绪",
                reason: "Seal 无法在本机启动设备配对。",
                recovery: "在系统设置中允许 Seal 使用本地网络后重试",
                code: "SEAL-PAIR-217"
            )
        }
        return failure(
            title: "未完成设备配对",
            reason: "系统未完成与 Seal 的配对确认。",
            recovery: "在开发者模式中选择 Seal，完成确认后重试",
            code: "SEAL-PAIR-218"
        )
    }

    /// Read the selected document before waiting to replace the active device session.
    @discardableResult
    func importPairingFile(at sourceURL: URL) async -> Bool {
        guard let pairingStore, !isImportingPairingFile else { return false }
        isImportingPairingFile = true
        defer { isImportingPairingFile = false }
        recordCurrentNetworkStep("开始导入配对文件")

        do {
            let pickedFile = try await Task.detached(priority: .userInitiated) {
                try PairingStore.readPickedFile(at: sourceURL)
            }.value
            guard let operationLease = await acquireOperation(.resettingPairing) else {
                if !Task.isCancelled { alertFailure = operationConflictFailure(requested: .resettingPairing) }
                return false
            }
            defer { releaseOperation(operationLease) }
            pairingRecord = try await pairingStore.importPickedFile(pickedFile)
            if pairingRecord?.isPaired == true {
                try? await logStore?.append(category: .pairing, message: "重复导入同一份配对文件，保留已验证状态")
                recordCurrentNetworkStep("已保留当前配对文件")
                return true
            }
            await resetConnectionAfterPairingImport()
            // The foreground monitor starts passive verification after the import lease is released.
            let transport: String
            if pairingRecord?.isRemotePairing == true {
                transport = (try? await pairingStore.lockdownFallbackContents()) == nil
                    ? "RemotePairing" : "RemotePairing + Lockdown"
            } else {
                transport = "Lockdown"
            }
            try? await logStore?.append(
                category: .pairing,
                message: "已保存配对文件（\(transport)），等待设备连接验证"
            )
            recordCurrentNetworkStep("配对文件导入成功（\(transport)）")
            return true
        } catch let failure as ImportFailure {
            alertFailure = failure
            recordCurrentNetworkStep("配对文件导入失败（\(failure.code)）")
            try? await logStore?.append(
                category: .pairing,
                level: .error,
                message: "手动导入配对文件失败",
                code: failure.code
            )
            return false
        } catch {
            alertFailure = Self.failure(
                title: "无法保存配对文件",
                reason: "Seal 未能把配对文件保存到本机。",
                recovery: "重新导入配对文件",
                code: "SEAL-PAIR-208"
            )
            recordCurrentNetworkStep("配对文件保存失败（SEAL-PAIR-208）")
            try? await logStore?.append(
                category: .pairing,
                level: .error,
                message: "手动导入配对文件保存失败",
                code: "SEAL-PAIR-208"
            )
            return false
        }
    }

    private func resetConnectionAfterPairingImport() async {
        pairingCredentialsRevision += 1
        await installChannel?.resetWithDiagnosticContext()
        diagnosticState = .idle
        phoneTunnelStatus = .unchecked
        installDiagnostics = .empty
    }

    /// 仅返回经过 PairingStore 复核的凭据数据；调用方交由系统文件保存器，不写入日志或额外目录。
    func pairingFileDataForExport() async -> Data? {
        guard let pairingStore else { return nil }
        do {
            return try await pairingStore.exportData()
        } catch let failure as ImportFailure {
            alertFailure = failure
            return nil
        } catch {
            alertFailure = Self.failure(
                title: "无法导出配对文件",
                reason: "本机配对文件无法读取或校验未通过。",
                recovery: "重新导入配对文件后再试",
                code: "SEAL-PAIR-209a"
            )
            return nil
        }
    }

    func testConnection() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 测试连接")
        await load(force: true)
        guard diagnosticState != .running, installChannel != nil else { return }
        guard accounts.isEmpty == false,
              let accountClient,
              let keychain,
              let accountRepository else {
            diagnosticState = .failed(
                Self.failure(
                    title: "缺少签名账号",
                    reason: "尚未添加 Apple ID",
                    recovery: "添加账号",
                    code: "SEAL-AUTH-104e"
                )
            )
            return
        }
        guard pairingRecord != nil else {
            diagnosticState = .failed(
                Self.failure(
                    title: "设备未配对",
                    reason: "尚未完成当前设备配对",
                    recovery: "连接设备",
                    code: "SEAL-PAIR-203"
                )
            )
            return
        }

        let selected = activeAccount
            ?? accounts.first(where: { AccountAvailabilityPolicy.isSelectable($0) })
            ?? accounts.first
        guard var account = selected else { return }
        if activeAccountID != account.id {
            activeAccountID = account.id
            await signingPreferenceStore?.setActiveAccountID(account.id)
        }

        diagnosticState = .running
        do {
            guard let storedSecret = try await keychain.load(accountID: account.id, accountIdentifier: account.accountIdentifier) else {
                await persistVerificationFailure(.localCredentialsMissing, for: account)
                throw Self.failure(
                    title: "账号需要验证",
                    reason: "本机没有当前 Apple ID 的登录凭据。",
                    recovery: "重新验证 Apple ID",
                    code: "SEAL-AUTH-105e"
                )
            }
            let secret = try await ensurePortalSession(
                account: account,
                secret: storedSecret,
                operation: .validateAccount
            )

            do {
                try await accountClient.validate(account: account, secret: secret)
                account.status = .verified
                account.verificationFailureReason = nil
                account.maskedEmail = AppleAccountClient.mask(secret.email)
                account.lastVerifiedAt = Date()
                try await accountRepository.save(account)
            } catch let failure as ImportFailure {
                if let reason = AppleServiceFailurePolicy.verificationFailureReason(for: failure) {
                    await persistVerificationFailure(reason, for: account)
                }
                throw failure
            } catch {
                // anisette 候选全灭必须排在泛化网络判据之前：它同为网络错误，但根源是
                // 本机网络连不上 anisette 服务，与 Apple 开发者服务无关（SEAL-ANI-116，
                // 与 FailureClassifier 同口径，见 parts-0152/part-6.md §4）。
                if AppleServiceFailurePolicy.transportAttribution(for: error) == .anisetteServersUnreachable {
                    throw AppleServiceFailurePolicy.anisetteServersUnreachableFailure(
                        underlying: error,
                        operation: .validateAccount,
                        origin: .authentication
                    )
                }
                if AppleServiceFailurePolicy.isNetworkError(error) {
                    throw AppleServiceFailurePolicy.networkFailure(
                        underlying: error,
                        operation: .validateAccount
                    )
                }
                throw Self.failure(
                    title: "无法验证 Apple ID",
                    reason: "Apple 验证返回了未知错误，账号状态未改变。",
                    recovery: "稍后重试；如持续失败再重新验证 Apple ID",
                    code: "SEAL-VERIFY-500"
                )
            }

            await refreshCertificateInventory(for: account, force: true)
            if let failure = certificateInventoryFailures[account.id] {
                throw failure
            }
            await runInstallChannelCheck(successMessage: "签名环境检测正常")
        } catch let failure as ImportFailure {
            await finishInstallChannelCheckWithFailure(
                failure,
                logMessage: "签名环境检测失败"
            )
        } catch {
            await finishInstallChannelCheckWithFailure(
                Self.localDevVPNUnavailableFailure,
                logMessage: "签名环境检测失败"
            )
        }
    }

    private func persistVerificationFailure(
        _ reason: AccountVerificationFailureReason,
        for account: AppleAccountRecord
    ) async {
        guard let accountRepository else { return }
        var updated = account
        updated.status = .needsVerification
        updated.verificationFailureReason = reason
        try? await accountRepository.save(updated)
    }

    private func repairLegacyAccountStatuses(
        _ records: [AppleAccountRecord]
    ) async throws -> ([AppleAccountRecord], Set<UUID>) {
        guard let accountRepository, let keychain else { return (records, []) }
        var repaired = records
        var unavailableIDs = Set<UUID>()
        for index in repaired.indices {
            // 更新覆盖安装可能改变钥匙串访问组。账号记录仍显示“已验证”时也要核对
            // 本机凭据，避免等到签名失败才让用户知道账号需要重新验证。
            let hasLocalSecret: Bool
            do {
                let secret = try await keychain.load(
                    accountID: repaired[index].id,
                    accountIdentifier: repaired[index].accountIdentifier
                )
                hasLocalSecret = secret.map {
                    !repaired[index].accountIdentifier.isEmpty && $0.accountIdentifier == repaired[index].accountIdentifier
                } ?? false
            } catch CredentialVaultFileStoreError.missingEncryptionKey {
                unavailableIDs.insert(repaired[index].id)
                continue
            } catch {
                // 读失败不等于凭据缺失；保留原状态，后续操作会报告存储错误。
                continue
            }
            if !hasLocalSecret, repaired[index].status == .needsVerification,
               let reason = repaired[index].verificationFailureReason, reason != .localCredentialsMissing {
                // 暂时读不到凭据时不能覆盖 Apple 已明确给出的认证失败原因。
                continue
            }
            if hasLocalSecret == false,
               (repaired[index].status != .needsVerification
                    || repaired[index].verificationFailureReason != .localCredentialsMissing) {
                repaired[index].status = .needsVerification
                repaired[index].verificationFailureReason = .localCredentialsMissing
                try await accountRepository.save(repaired[index])
                continue
            }
            let status = AccountAvailabilityPolicy.repairedStatus(
                for: repaired[index],
                hasLocalSecret: hasLocalSecret
            )
            guard status != repaired[index].status else { continue }
            repaired[index].status = status
            repaired[index].verificationFailureReason = nil
            try await accountRepository.save(repaired[index])
        }
        let missing = repaired.filter { $0.verificationFailureReason == .localCredentialsMissing }.count
        if missing > 0 || !unavailableIDs.isEmpty {
            try? await logStore?.append(category: .account, level: .warning,
                message: "凭据核验：本地未找到 \(missing)，保险库钥匙不可读 \(unavailableIDs.count)")
        }
        return (repaired, unavailableIDs)
    }

    func verifiedDeviceConnectionSnapshot() async -> VerifiedDeviceConnection? {
        guard let connection = await installChannel?.verifiedConnectionSnapshot(),
              let pairingRecord, pairingRecord.isPaired,
              let identifier = pairingRecord.effectiveDeviceIdentifier,
              PairingDeviceIdentity.matches(identifier, connection.deviceIdentifier) else { return nil }
        return connection
    }

    func testLocalDevVPN() async -> DiagnosticState? {
        guard diagnosticState != .running, !isWaitingForManualConnectionCheck else { return nil }
        recordCurrentNetworkStep("手动检查设备连接已开始")
        isWaitingForManualConnectionCheck = true
        defer { isWaitingForManualConnectionCheck = false }
        guard let lease = await acquireOperation(.resettingPairing) else {
            recordCurrentNetworkStep("设备连接正在使用，未执行手动检查")
            return nil
        }
        defer { releaseOperation(lease) }
        await load(force: true)
        guard diagnosticState != .running, installChannel != nil else { return nil }
        guard pairingRecord != nil else {
            recordCurrentNetworkStep("设备尚未配对，未执行手动检查")
            diagnosticState = .failed(
                Self.failure(
                    title: "设备未配对",
                    reason: "检测连接前需要先完成当前设备配对",
                    recovery: "连接设备",
                    code: "SEAL-PAIR-203a"
                )
            )
            return diagnosticState
        }
        let hasWiFi = await DeviceTunnelLink.hasUsableWiFi()
        let useCellular = if !hasWiFi, pairingRecord?.isPaired == true {
            await DeviceTunnelLink.hasUsableCellular()
        } else {
            false
        }
        guard !Task.isCancelled else { return nil }
        phoneTunnelStatus = .checking
        if hasWiFi || useCellular {
            await SealPacketTunnelController.shared.prepareForDeviceWork()
        }
        let revision = pairingCredentialsRevision
        await runInstallChannelCheck(
            successMessage: "设备连接已验证", prefersCellularLoopback: useCellular
        )
        if case .ready = diagnosticState {
            phoneTunnelStatus = .ready
            foregroundDeviceConnection = await verifiedDeviceConnectionSnapshot()
            recordCurrentNetworkStep("设备连接手动检查通过")
        } else if case .failed(let failure) = diagnosticState {
            phoneTunnelStatus = .verificationFailed
            guard !Task.isCancelled, revision == pairingCredentialsRevision else { return nil }
            foregroundDeviceConnection = nil
            recordCurrentNetworkStep("设备连接手动检查未通过（\(failure.code)）")
        } else {
            phoneTunnelStatus = .unchecked
        }
        if PhonePairingPresentationPolicy(
            majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        ).usesPhonePairing {
            phonePairingState = Self.phonePairingStateAfterAutomaticCheck(
                diagnosticState: diagnosticState,
                isPaired: pairingRecord?.isPaired == true
            )
        }
        return Task.isCancelled || diagnosticState == .idle ? nil : diagnosticState
    }

    private func firstPairingConnectionAvailable() async -> Bool {
        let wifi = await DeviceTunnelLink.hasUsableWiFi()
        return PairingValidationStartPolicy.shouldStartAutomatically(
            wifiAvailable: wifi, loopbackAvailable: DeviceTunnelLink.isInterfacePresent
        )
    }

    static func missingFirstPairingConditions(wifi: Bool?, loopback: Bool?) -> String? {
        switch (wifi, loopback) {
        case (false?, false?): "请连接 Wi‑Fi 并开启回环工具"
        case (false?, _): "请连接 Wi‑Fi"
        case (_, false?): "请开启回环工具"
        default: nil
        }
    }

    private func runInstallChannelCheck(successMessage: String, prefersCellularLoopback: Bool = false) async {
        guard let installChannel else { return }
        let revision = pairingCredentialsRevision
        let canRestorePendingPairing = pairingRecord?.validatedAt == nil
            && (pairingRecord?.validationStatus == .unverified || pairingRecord?.validationStatus == .validating
                || pairingRecord?.validationStatus == .credentialsRejected)
        if let pairingRecord, !pairingRecord.isPaired,
           !(await firstPairingConnectionAvailable()) {
            diagnosticState = .idle
            installDiagnostics = .empty
            return
        }
        guard !Task.isCancelled, revision == pairingCredentialsRevision else { return }
        diagnosticState = .running
        var credentials: String?
        if let pairingStore, pairingRecord != nil {
            do {
                credentials = try await pairingStore.contents()
                pairingRecord = try await pairingStore.markValidating()
            } catch {
                let failure = Self.failure(
                    title: "配对验证失败",
                    reason: "无法保存设备配对的验证结果。",
                    recovery: "请稍后重新检测",
                    code: "SEAL-PAIR-206"
                )
                diagnosticState = .failed(failure)
                alertFailure = failure
                return
            }
        }
        let diagnostics: InstallChannelDiagnostics
        if prefersCellularLoopback {
            do {
                let identifier = try await installChannel.startForCellularInstallation(briefly: false)
                diagnostics = InstallChannelDiagnostics(
                    steps: InstallDiagnosticStepKind.allCasesForDisplay.map { .init(kind: $0, status: .passed) },
                    deviceIdentifier: identifier, failure: nil
                )
            } catch is CancellationError {
                diagnosticState = .idle
                return
            } catch {
                diagnostics = InstallChannelDiagnostics(
                    steps: InstallChannelDiagnostics.empty.steps,
                    deviceIdentifier: nil, failure: (error as? ImportFailure) ?? Self.localDevVPNUnavailableFailure
                )
            }
        } else {
            diagnostics = await installChannel.diagnose()
        }
        guard revision == pairingCredentialsRevision else { return }
        if Task.isCancelled {
            await refreshStoredPairing()
            if revision == pairingCredentialsRevision { diagnosticState = .idle }
            return
        }
        installDiagnostics = diagnostics
        if diagnostics.isReady, let deviceIdentifier = diagnostics.deviceIdentifier {
            if let pairingStore {
                do {
                    pairingRecord = try await pairingStore.markValidated(
                        deviceIdentifier: deviceIdentifier, matchingCredentials: credentials
                    )
                } catch is CancellationError {
                    await refreshStoredPairing()
                    if revision == pairingCredentialsRevision { diagnosticState = .idle }
                    return
                } catch let failure as ImportFailure {
                    await finishInstallChannelCheckWithFailure(
                        failure,
                        diagnostics: diagnostics,
                        canRestorePendingPairing: canRestorePendingPairing,
                        logMessage: "设备配对校验失败"
                    )
                    return
                } catch {
                    await finishInstallChannelCheckWithFailure(
                        Self.failure(
                            title: "配对验证失败",
                            reason: "无法保存当前设备的配对验证结果。",
                            recovery: "请稍后重新检测",
                            code: "SEAL-PAIR-207b"
                        ),
                        diagnostics: diagnostics,
                        logMessage: "设备配对校验失败"
                    )
                    return
                }
            }
            markPhoneConnectionVerified(deviceIdentifier)
            try? await logStore?.append(category: .pairing, message: "设备身份验证通过，配对状态已保存")
            try? await logStore?.append(category: .installation, message: successMessage)
            return
        }
        await finishInstallChannelCheckWithFailure(
            diagnostics.failure ?? Self.localDevVPNUnavailableFailure,
            diagnostics: diagnostics,
            canRestorePendingPairing: canRestorePendingPairing,
            logMessage: "设备隧道检测失败"
        )
    }

    private static func shouldRollbackPairing(after failure: ImportFailure) -> Bool {
        ["SEAL-PAIR-205", "SEAL-PAIR-206", "SEAL-PAIR-206a", "SEAL-PAIR-211", "SEAL-INSTALL-703"].contains(failure.code)
    }

    private func finishInstallChannelCheckWithFailure(
        _ failure: ImportFailure,
        diagnostics: InstallChannelDiagnostics? = nil,
        canRestorePendingPairing: Bool = false,
        allowsTunnelRecovery: Bool = true,
        logMessage: String
    ) async {
        var effectiveFailure = failure
        var effectiveDiagnostics = diagnostics
        if canRestorePendingPairing, Self.shouldRollbackPairing(after: failure), let pairingStore {
            do {
                if let restored = try await pairingStore.restoreBackupIfPresent() {
                    pairingRecord = restored
                    pairingCredentialsRevision += 1
                    await installChannel?.resetWithDiagnosticContext()
                    try? await logStore?.append(
                        category: .pairing,
                        message: "新配对信息验证失败，已自动恢复上一份可用配对信息"
                    )
                    // The foreground monitor notices the replacement and validates the
                    // restored credentials passively, with its normal retry schedule.
                    if !allowsTunnelRecovery {
                        installDiagnostics = .empty
                        phoneTunnelStatus = .unchecked
                        diagnosticState = .idle
                        return
                    }
                    if let installChannel {
                        let recoveryDiagnostics = await installChannel.diagnose()
                        effectiveDiagnostics = recoveryDiagnostics
                        if recoveryDiagnostics.isReady,
                           let deviceIdentifier = recoveryDiagnostics.deviceIdentifier {
                            do {
                                pairingRecord = try await pairingStore.markValidated(
                                    deviceIdentifier: deviceIdentifier
                                )
                                markPhoneConnectionVerified(deviceIdentifier)
                                installDiagnostics = recoveryDiagnostics
                                try? await logStore?.append(
                                    category: .pairing,
                                    message: "上一份配对信息已恢复并重新验证成功"
                                )
                                return
                            } catch let restoreFailure as ImportFailure {
                                effectiveFailure = restoreFailure
                            } catch {
                                effectiveFailure = Self.failure(
                                    title: "配对恢复验证失败",
                                    reason: "上一份配对信息已恢复，但验证结果无法保存。",
                                    recovery: "重新检测",
                                    code: "SEAL-PAIR-210"
                                )
                            }
                        } else if let recoveryFailure = recoveryDiagnostics.failure {
                            effectiveFailure = recoveryFailure
                        }
                    }
                }
            } catch {
                effectiveFailure = Self.failure(
                    title: "配对恢复失败",
                    reason: "新配对信息不可用，且上一份配对信息未能自动恢复。",
                    recovery: "重新配对",
                    code: "SEAL-PAIR-209"
                )
                alertFailure = effectiveFailure
            }
        }
        if let pairingStore {
            do {
                pairingRecord = try await pairingStore.markPendingValidation()
            } catch {
                alertFailure = Self.failure(
                    title: "配对状态保存失败",
                    reason: "设备隧道检测失败后，配对状态没能保存到本机。",
                    recovery: "请稍后重新检测",
                    code: "SEAL-PAIR-208b"
                )
            }
        }
        await load(force: true)
        if let effectiveDiagnostics {
            installDiagnostics = effectiveDiagnostics
            phoneTunnelStatus = .verificationFailed
        }
        diagnosticState = .failed(effectiveFailure)
        try? await logStore?.append(
            category: .installation,
            level: .error,
            message: "\(logMessage)｜\(effectiveFailure.title)｜\(effectiveFailure.reason)",
            code: effectiveFailure.code
        )
    }

    private func markPhoneConnectionVerified(_ deviceIdentifier: String) {
        switch phonePairingState {
        case .waitingForLocalDevVPN:
            phonePairingState = .completed
        default:
            break
        }
        phoneTunnelStatus = .ready
        diagnosticState = .ready(deviceIdentifier: deviceIdentifier)
    }

    func requestWelcomeNotifications(canPresent: () -> Bool) async -> Bool {
        guard let notificationScheduler else { return true }
        guard await notificationScheduler.authorizationStatus() == .notDetermined else {
            await refreshNotificationStatus()
            return true
        }
        guard canPresent() else { return false }
        if (try? await notificationScheduler.requestAuthorization()) == true {
            await applyNotificationPreference(true, alreadyAuthorized: true)
        } else {
            await refreshNotificationStatus()
        }
        return true
    }

    func setNotificationsEnabled(_ enabled: Bool) async {
        await applyNotificationPreference(enabled, alreadyAuthorized: false)
    }

    private func applyNotificationPreference(_ enabled: Bool, alreadyAuthorized: Bool) async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 设置通知开关: \(enabled)")
        guard let notificationScheduler,
              let notificationPreferences,
              let appStore else { return }
        do {
            if enabled && !alreadyAuthorized {
                let authorization = await notificationScheduler.authorizationStatus()
                let granted = authorization == .notDetermined
                    ? try await notificationScheduler.requestAuthorization() : authorization != .denied
                guard granted else {
                    notificationPreferences.isEnabled = false
                    notificationsEnabled = false
                    notificationStatus = await notificationScheduler.status(sealEnabled: false)
                    throw Self.failure(
                        title: "通知未开启",
                        reason: "请在系统设置中允许 Seal 发送通知。",
                        recovery: "前往 iPhone「设置」>「Seal」>「通知」，允许通知后重试。",
                        code: "SEAL-NOTIFY-001"
                    )
                }
            }
            notificationPreferences.isEnabled = enabled
            notificationsEnabled = enabled
            try await notificationScheduler.reschedule(
                apps: try await appStore.fetchAll(),
                enabled: enabled,
                leadHours: reminderHours
            )
            if !enabled {
                // 关闭到期提醒时同时撤销官方源授权提醒，避免残留通知。
                await OfficialSourceExpiryReminder.shared.update(entitlement: nil)
            }
            notificationStatus = await notificationScheduler.status(sealEnabled: enabled)
        } catch let failure as ImportFailure {
            notificationStatus = await notificationScheduler.status(
                sealEnabled: notificationPreferences.isEnabled,
                schedulingFailure: failure.reason
            )
            alertFailure = failure
            try? await logStore?.append(category: .system, level: .error, message: failure.reason, code: failure.code)
        } catch {
            let diagnostic = NotificationSchedulingFailure.diagnostic(for: error)
            let failure = Self.failure(
                title: "无法设置提醒",
                reason: "提醒未能更新。",
                recovery: "去系统设置打开通知权限后重试",
                code: "SEAL-NOTIFY-002a"
            )
            notificationStatus = await notificationScheduler.status(
                sealEnabled: notificationPreferences.isEnabled,
                schedulingFailure: failure.reason
            )
            alertFailure = failure
            try? await logStore?.append(category: .system, level: .error, message: "SEAL-NOTIFY-002a 底层诊断：\(diagnostic)", code: failure.code)
        }
    }

    @objc private func refreshNotificationStatusAfterRenewal() {
        Task { @MainActor in
            await self.refreshNotificationStatus()
        }
    }

    /// 轻量刷新通知状态：每次进页面都调，不受 hasLoaded 守卫影响。
    @MainActor
    func refreshNotificationStatus() async {
        // 两阶段提交：.sealRenewalCompleted 在重排完成后才发，直接读就是新的，不用睡2秒
        guard let notificationScheduler, let notificationPreferences else { return }
        notificationStatus = await notificationScheduler.status(sealEnabled: notificationPreferences.isEnabled)
    }

    /// 页面进入只复用空闲维护，其他操作占用时仍可查看存储统计。
    func refreshStorageOnEntry() async {
        guard !Task.isCancelled else { return }
        _ = await maintenanceJob?.sweepLocalStorageIfIdle()
        guard !Task.isCancelled else { return }
        await refreshStorageUsage()
    }

    func refreshStorageUsage() async {
        guard let fileStore else {
            return
        }
        do {
            let apps: [AppRecord]?
            if let appStore {
                apps = try await appStore.fetchAll()
            } else {
                apps = nil
            }
            let history: [SigningHistoryRecord]
            if let signingHistoryStore {
                history = (try? await signingHistoryStore.records()) ?? []
            } else {
                history = []
            }
            storageUsage = try await fileStore.storageUsage(apps: apps, signingHistory: history)
            reclaimableSignedIPACacheCount = (apps ?? []).count {
                SignedIPACacheCleanupPolicy.decision(for: $0) == .reclaimable
            }
            hasStorageUsageSnapshot = true
        } catch {
            // Keep the previous snapshot if the refresh is interrupted.
        }
    }

    func clearTemporaryFiles() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 清理临时缓存")
        guard let fileStore else { return }
        guard let operationLease = await acquireOperation(.maintainingStorage) else {
            alertFailure = operationConflictFailure(requested: .maintainingStorage)
            return
        }
        defer { releaseOperation(operationLease) }
        do {
            await refreshStorageUsage()
            let temporaryBefore = storageUsage.temporary
            try await fileStore.clearTemporaryFiles()
            await refreshStorageUsage()
            storageMaintenanceSummary = StorageMaintenanceSummary.temporaryCacheCleared(
                freedBytes: temporaryBefore - storageUsage.temporary
            )
            try? await logStore?.append(
                category: .system,
                message: "临时缓存与签名工作区已清理"
            )
        } catch {
            alertFailure = Self.failure(
                title: "无法清理缓存",
                reason: "临时文件仍在使用，无法清理。",
                recovery: "稍后重新清理",
                code: "SEAL-STORAGE-001a"
            )
        }
    }

    func clearUnusedStorageFiles() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 清理未使用文件")
        guard let fileStore, let appStore else { return }
        guard let operationLease = await acquireOperation(.maintainingStorage) else {
            guard !Task.isCancelled else { return }
            alertFailure = operationConflictFailure(requested: .maintainingStorage)
            return
        }
        defer { releaseOperation(operationLease) }
        do {
            await refreshStorageUsage()
            let reclaimableBefore = storageUsage.temporary + storageUsage.orphaned
            let apps = try await appStore.fetchAll()
            guard !Task.isCancelled else { return }
            try await fileStore.clearTemporaryFiles()
            // 这里是用户主动清理，且整个清理期间持有 .maintainingStorage 租约
            // （OperationCoordinator 单槽 ⇒ 不会有并发导入新建目录），
            // 因此不需要「新建保护期」——用户就是要立刻把空间释放出来。
            try await fileStore.clearOrphanedAppFiles(
                validAppIDs: Set(apps.map(\.id)),
                minimumAge: 0
            )
            await refreshStorageUsage()
            storageMaintenanceSummary = StorageMaintenanceSummary.unusedFilesCleared(
                freedBytes: reclaimableBefore - storageUsage.temporary - storageUsage.orphaned
            )
            try? await logStore?.append(
                category: .system,
                message: "临时缓存和未使用文件已清理；签名缓存、Apple ID 凭据和设备配对信息已保留"
            )
        } catch {
            alertFailure = Self.failure(
                title: "无法清理未使用文件",
                reason: "部分文件仍在使用或本地记录无法读取。",
                recovery: "稍后重新清理",
                code: "SEAL-STORAGE-002"
            )
        }
    }

    /// 清理可再生成的已签名 IPA。原始 IPA、安装记录和用户偏好一律保留。
    func clearStoredSignedPackages() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 清理已签名 IPA")
        guard let fileStore, let appStore else { return }
        guard let operationLease = await acquireOperation(.maintainingStorage) else {
            alertFailure = operationConflictFailure(requested: .maintainingStorage)
            return
        }
        defer { releaseOperation(operationLease) }

        do {
            await refreshStorageUsage()
            let signedBefore = storageUsage.signedIPAs
            let records = try await appStore.fetchAll()

            for record in records where SignedIPACacheCleanupPolicy.decision(for: record) == .reclaimable {
                var clearedRecord = record
                clearedRecord.clearSignedIPACacheMetadata()

                // 元数据只标记缓存缺失，绝不改写已安装身份/续签资格。
                try await appStore.save(clearedRecord)
                do {
                    try await fileStore.removeSignedIPACache(appID: record.id)
                } catch {
                    // 删除未完成时恢复原记录，确保用户仍可正常复用现有签名包。
                    try? await appStore.save(record)
                    throw error
                }
            }

            await refreshStorageUsage()
            storageMaintenanceSummary = StorageMaintenanceSummary.signedPackagesCleared(
                freedBytes: signedBefore - storageUsage.signedIPAs
            )
            try? await logStore?.append(
                category: .system,
                message: "已释放可重建安装缓存；原始 IPA、已安装身份、描述文件、账号和设备配对信息均已保留"
            )
        } catch {
            alertFailure = Self.failure(
                title: "无法清理签名包",
                reason: "部分已签名 IPA 正在使用或本地记录无法更新。",
                recovery: "稍后重新清理",
                code: "SEAL-STORAGE-003"
            )
        }
    }

    func clearIPAAndSigningCache() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 清理 IPA 和签名缓存")
        await clearUnusedStorageFiles()
    }

    /// Legacy API retained for call-site compatibility.
    /// Its name now matches the real operation: reclaim regenerable signed IPA packages.
    func clearSignedIPACache() async {
        await clearStoredSignedPackages()
    }

    func clearLogs() async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 清除日志")
        guard let logStore else { return }
        do {
            try await logStore.clear()
        } catch {
            alertFailure = Self.failure(
                title: "无法清理日志",
                reason: "日志文件仍在使用，无法清理。",
                recovery: "稍后重新清理",
                code: "SEAL-LOG-001"
            )
        }
    }

    /// 日志页等待 actor 完成写入后才打开分享面板，避免首次导出读到不存在的旧文件。
    func materializeLogExport() async throws -> URL {
        guard let logStore else {
            throw ImportFailure(
                title: "无法导出日志",
                reason: "日志服务尚未就绪。",
                recovery: "返回后稍候再试",
                code: "SEAL-LOG-002",
                condition: .logServiceUnavailable,
                action: .retry,
                retryDisposition: .manual,
                operation: .exportLog,
                origin: .logStore
            )
        }
        do {
            let widgetSummary: String
            if let configured = try? await HardTimeout.run(seconds: 2, {
                try await SealWidgetPublisher.desktopConfigurations()
            }) {
                let received = Set(SealWidgetSnapshot.timelineReadReceipts().map(\.kind))
                let small = received.contains(SealWidgetSnapshot.widgetKind) ? "有" : "无"
                let medium = received.contains(SealWidgetSnapshot.overviewKind) ? "有" : "无"
                widgetSummary = "本版桌面小组件：小号配置 \(configured.small) 个、时间线回报=\(small)，中号配置 \(configured.medium) 个、时间线回报=\(medium)。"
            } else {
                widgetSummary = "本版桌面小组件：系统未返回组件配置。"
            }
            try? await logStore.append(category: .system, level: .info, message: widgetSummary)
            return try await logStore.materializeExport()
        } catch {
            throw ImportFailure(
                title: "无法导出日志",
                reason: "日志文件写入失败：\(error.localizedDescription)",
                recovery: "检查可用存储空间后重试",
                code: "SEAL-LOG-002",
                condition: .logExportFileInvalid,
                action: .retry,
                retryDisposition: .manual,
                operation: .exportLog,
                origin: .logStore
            )
        }
    }

    func logEntriesForViewing() async -> [SealLogEntry] {
        guard let logStore, let entries = try? await logStore.entries() else { return [] }
        return await Task.detached(priority: .userInitiated) {
            LogViewerPolicy.visibleEntries(entries)
        }.value
    }

    func resetCertificate(for account: AppleAccountRecord) async {
        try? await logStore?.append(category: .system, level: .info, message: "[SEAL-OP] 重置证书: 账号 \(account.id.uuidString.prefix(8))")
        guard let accountRepository else { return }
        guard let operationLease = await acquireOperation(.managingCertificate, accountID: account.id) else {
            alertFailure = operationConflictFailure(requested: .managingCertificate)
            return
        }
        defer { releaseOperation(operationLease) }
        var updated = account
        updated.certificateSerialNumber = nil
        updated.selectedCertificateSerialNumber = nil
        do {
            try await accountRepository.save(updated)
            try await keychain?.clearSigningMaterial(accountID: account.id)
            invalidateCertificateInventoryRefresh(for: account.id)
            certificateInventories[account.id] = nil
            await load(force: true)
            try? await logStore?.append(
                category: .account,
                message: "本地签名证书缓存已清除，下次签名会重新申请证书"
            )
        } catch {
            alertFailure = Self.failure(
                title: "无法更新证书",
                reason: "清除时的证书记录或本机缓存保存失败。",
                recovery: "重新清除；仍失败请重新验证 Apple ID",
                code: "SEAL-CERT-101"
            )
        }
    }

    private func operationConflictFailure(requested: OperationCoordinator.Kind) -> ImportFailure {
        operationCoordinator?.conflictFailure(requested: requested)
            ?? Self.failure(
                title: "暂时无法执行",
                reason: "另一项操作仍在完成，为避免签名、证书或文件状态互相覆盖，当前操作已阻止。",
                recovery: "等待当前操作完成后重试",
                code: "SEAL-OP-001"
            )
    }

    private func beginCertificateOperation(for accountID: UUID) -> Bool {
        guard certificateOperationAccountIDs.contains(accountID) == false else { return false }
        certificateOperationAccountIDs.insert(accountID)
        return true
    }

    private func endCertificateOperation(for accountID: UUID) {
        certificateOperationAccountIDs.remove(accountID)
    }

    private func acquireOperation(
        _ kind: OperationCoordinator.Kind,
        appID: UUID? = nil,
        accountID: UUID? = nil
    ) async -> OperationCoordinator.Lease? {
        guard let operationCoordinator else {
            return .uncoordinated(kind, appID: appID, accountID: accountID)
        }
        // 自动等待当前操作完成，不弹"暂时无法执行"弹窗
        return await operationCoordinator.beginWaiting(kind, appID: appID, accountID: accountID)
    }

    private func releaseOperation(_ lease: OperationCoordinator.Lease) {
        operationCoordinator?.end(lease)
    }

    static func preview() -> SettingsViewModel {
        let model = SettingsViewModel()
        model.accounts = [
            AppleAccountRecord(
                maskedEmail: "d***@icloud.com",
                accountIdentifier: "preview-account",
                teamID: "PREVIEWTEAM",
                teamName: "个人团队",
                isFreeTeam: true,
                status: .verified,
                certificateSerialNumber: "PREVIEW-CERTIFICATE",
                selectedCertificateSerialNumber: "PREVIEW-CERTIFICATE",
                lastVerifiedAt: Date()
            )
        ]
        model.activeAccountID = model.accounts.first?.id
        model.fullAccountEmails[model.accounts[0].id] = "demo@icloud.com"
        model.pairingRecord = PairingRecord(
            deviceIdentifier: "PREVIEW-DEVICE",
            isRemotePairing: true
        )
        return model
    }

    func setBuiltInVPNEnabled(_ enabled: Bool) {
        recordCurrentNetworkStep(enabled ? "请求开启 Seal 内置回环" : "请求关闭 Seal 内置回环")
        SealPacketTunnelController.shared.setEnabled(enabled)
    }

    private static var localDevVPNUnavailableFailure: ImportFailure {
        SealVPNRoutePolicy.unavailableFailure
    }


    private static func failure(
        title: String,
        reason: String,
        recovery: String,
        code: String
    ) -> ImportFailure {
        ImportFailure(
            title: title,
            reason: reason,
            recovery: recovery,
            code: code
        )
    }
}

private enum LocalCertificateP12Inspection {
    struct Result: Sendable {
        let isReadable: Bool
        let serialMatches: Bool
        let hasPrivateKey: Bool
        let expirationDate: Date?
    }

    static func inspect(_ p12: Data?, expectedSerial: String) async -> Result {
        guard let p12 else {
            return Result(
                isReadable: false,
                serialMatches: false,
                hasPrivateKey: false,
                expirationDate: nil
            )
        }
        return await Task.detached(priority: .utility) {
            guard let certificate = try? ALTCertificate(p12Data: p12, password: nil) else {
                return Result(
                    isReadable: false,
                    serialMatches: false,
                    hasPrivateKey: false,
                    expirationDate: nil
                )
            }
            let matches = SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
                == SigningCertificateSelectionPolicy.normalizedSerialNumber(expectedSerial)
            let expirationDate = certificate.data
                .flatMap(X509CertificateValidityReader.validity(from:))?.notAfter
            return Result(
                isReadable: true,
                serialMatches: matches,
                hasPrivateKey: certificate.privateKey.isEmpty == false,
                expirationDate: expirationDate
            )
        }.value
    }

    static func matchingSerials(_ candidates: [(String, Data)]) async -> Set<String> {
        await Task.detached(priority: .utility) {
            Set(candidates.compactMap { serial, p12 -> String? in
                guard let certificate = try? ALTCertificate(p12Data: p12, password: nil) else {
                    return nil
                }
                let normalizedSerial = SigningCertificateSelectionPolicy.normalizedSerialNumber(serial)
                guard SigningCertificateSelectionPolicy.normalizedSerialNumber(certificate.serialNumber)
                    == normalizedSerial else { return nil }
                return normalizedSerial
            })
        }.value
    }
}
