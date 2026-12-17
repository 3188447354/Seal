import AltSign
import Foundation

@MainActor
struct AppContainer {
    let appsViewModel: AppsViewModel
    let sourcesViewModel: AppSourcesViewModel
    let settingsViewModel: SettingsViewModel
    let certificateExportHandler: CertificateExportHandler
    /// 后台保活（静音音频无限循环），只在签名/安装/续签任务进行且应用位于后台时启动。
    ///
    /// ⚠️ UI 测试与「存储初始化失败」两条分支传的是**不带日志**的实例：前者不该在测试里
    /// 真的放音频，后者连日志文件都没建起来。保活失败不影响续签本身（见该类的 `start()`）。
    let backgroundKeepAlive: BackgroundKeepAliveService
    /// 迁移/启动类日志用。UI 测试与「存储初始化失败」两条分支为 `nil`（那时日志文件都没建起来）。
    let logStore: SealLogStore?
    var widgetAppStore: CoreDataAppStore? = nil
    /// 设备安装通道。仅在应用前台或签名/安装/续签任务运行时预热；空闲后台不保留
    /// VPN 路由监听或设备通道。UI 测试与启动失败分支没有真实通道 ⇒ 为 `nil`。
    let installChannel: (any InstallChannel)?

    private init(appsViewModel: AppsViewModel, settingsViewModel: SettingsViewModel,
                 certificateExportHandler: CertificateExportHandler, backgroundKeepAlive: BackgroundKeepAliveService,
                 logStore: SealLogStore?, widgetAppStore: CoreDataAppStore? = nil, installChannel: (any InstallChannel)?) {
        self.appsViewModel = appsViewModel
        self.settingsViewModel = settingsViewModel
        self.certificateExportHandler = certificateExportHandler
        self.backgroundKeepAlive = backgroundKeepAlive
        self.logStore = logStore
        self.widgetAppStore = widgetAppStore
        self.installChannel = installChannel
        sourcesViewModel = AppSourcesViewModel(installChannel: installChannel, diagnostic: { [weak appsViewModel] message in
            await appsViewModel?.recordSourceRequestDiagnostic(message)
        })
    }

    /// 把升级前写入的 `WhenUnlocked` 钥匙串条目迁到「首次解锁后可读」——
    /// **这是「锁屏下快捷指令续签」的必要条件**（判据与原因见 `SealKeychainAccessibility`）。
    ///
    /// 🔴 **必须同步跑**：`SealApp.init()` 是进程最早执行点，快捷指令冷启动的续签在那之后
    /// 才读钥匙串 —— 做成 `Task` 会和续签抢时序（续签前那道通道等待**通常**够，但不保证）。
    ///
    /// 🔴 **必须有两个调用点**：
    ///   · `SealApp.init()`（正常启动）；
    ///   · `RootTabView` 的 `scenePhase == .active`（**补做**）。
    /// 只挂 init 有真实缺口：进程若在锁屏时被快捷指令冷启动，那次迁移会被系统拒绝
    /// （`errSecInteractionNotAllowed`），而保活又让这个进程活很久 —— 用户解锁后打开 Seal 时
    /// `init()` 不会再跑，迁移就一直没有机会做，锁屏续签会继续失败。
    ///
    /// 幂等：迁过一次后用 `KeychainAccessibilityMigrationMarker` 短路（避免刷日志）。
    func migrateKeychainAccessibilityIfNeeded() {
        guard let summary = KeychainAccessibilityMigrator.runSynchronously() else { return }
        Task { await KeychainAccessibilityMigrator.log(summary: summary, logStore: logStore) }
    }

    static func live(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> AppContainer {
        if let testModel = AppsViewModel.uiTestModel(arguments: arguments) {
            return AppContainer(
                appsViewModel: testModel,
                settingsViewModel: .preview(),
                certificateExportHandler: CertificateExportHandler(
                    keychain: KeychainVault(),
                    signingPreferenceStore: SigningPreferenceStore()
                ),
                backgroundKeepAlive: BackgroundKeepAliveService(logStore: nil),
                logStore: nil,
                installChannel: nil
            )
        }

        do {
            let fileManager = FileManager.default
            guard let applicationSupport = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first else {
                throw AppStoreError.invalidConfiguration
            }
            let sealDirectory = applicationSupport.appending(
                path: AppConfiguration.Paths.applicationSupportSubdirectory,
                directoryHint: .isDirectory
            )
            try fileManager.createDirectory(
                at: sealDirectory,
                withIntermediateDirectories: true
            )
            try CompleteFileProtector().protect(sealDirectory)

            // 先按运行构建切换日志。即使数据库初始化失败，也能保留本次启动的版本。
            let logStore = SealLogStore(
                fileURL: sealDirectory.appending(path: AppConfiguration.Paths.sealLogFile),
                launchBuildLabel: SealLogTextFormatter.currentBuildLabel
            )
            let appStore = try Self.makeAppStore(in: sealDirectory)
            let fileStore = try AppFileStore.live()
            let certificateRecoveryJournal = CertificateRecoveryJournalStore(
                fileURL: sealDirectory.appending(path: "CertificateRecoveryJournal.json")
            )
            let installRecoveryJournal = InstallRecoveryJournalStore(
                fileURL: sealDirectory.appending(path: AppConfiguration.Paths.installRecoveryJournalFile)
            )
            let accountRepository = ProtectedAccountRepository(
                fileURL: sealDirectory.appending(path: AppConfiguration.Paths.accountsFile)
            )
            let keychain = KeychainVault()
            let signingPreferenceStore = SigningPreferenceStore()
            let certificateExportHandler = CertificateExportHandler(
                keychain: keychain,
                signingPreferenceStore: signingPreferenceStore
            )
            let pairingStore = PairingStore(
                fileURL: sealDirectory.appending(path: AppConfiguration.Paths.pairingFile)
            )
            // logStore 必须先于 anisetteProvider / installChannel 构造：
            // anisette 链路与安装链路（尤其自替换）现在都会写全量操作日志。
            // 在这之前它一行日志都没有 —— 真机卡住时只剩「签名产物核验通过」然后一片空白。
            Task {
                await appStore.configureWidgetLogging(logStore)
                await appStore.scheduleWidgetRefresh()
            }
            SealLocalOTAInstaller.shared.logStore = logStore
            let anisetteProvider = AnisetteV3Client(logStore: logStore)

            // ── 把 AltSign 的日志接进 Seal 的日志文件 ────────────────────────────
            //
            // AltSign 全部走 `print()`，而 iOS 的 `print()` 只写 stdout —— 既不进
            // unified log，也不进 Seal 的日志文件。后果是认证失败时最关键的两行
            //   `sendAuthenticationRequest response Status: …`
            //   `sendAuthenticationRequest response Data: …`
            // （携带 Apple 返回的完整 `Status` 字典，即 `-80045` 的原始说明）
            // 在真机上完全不可见 —— 之前拿到的 6 份设备日志里一条 `[AltSign]` 都没有。
            //
            // 打开 verbose 并把内容转进 logStore，这类问题以后一次就能定位。
            // `AltSignLogging` 能在这里直接用，靠的是 AltSign 里的
            // `@_exported import SwiftBridge`（日志实现位于独立的 SwiftBridge target）。
            AltSignLogging.setLogging(true)
            AltSignLogging.relay = { message in
                Task { try? await logStore.append(category: .account, level: .info, message: message) }
            }
            let operationCoordinator = OperationCoordinator()
            let installChannel = MinimuxerInstallChannel(
                pairingStore: pairingStore,
                logDirectory: sealDirectory.appending(
                    path: AppConfiguration.Paths.minimuxerLogsSubdirectory,
                    directoryHint: .isDirectory
                ),
                onDemandActivator: SealVPNOnDemandActivator(logStore: logStore),
                logStore: logStore,
                operationCoordinator: operationCoordinator
            )
            let deviceInstalledAppScanner = DeviceInstalledAppScanner(
                operationCoordinator: operationCoordinator,
                pairingStore: pairingStore,
                logStore: logStore
            )
            let workflow = ImportWorkflow(
                parser: IPAParserService(),
                fileStore: fileStore,
                appStore: appStore,
                runningSealBundleIdentifier: Bundle.main.bundleIdentifier,
                runningSealCanonicalBundleIdentifier: Bundle.main.object(
                    forInfoDictionaryKey: "SealOriginalBundleIdentifier"
                ) as? String ?? "com.mjorb.seal",
                runningSealBuildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                runningSealUsesDistributionCertificate: ProvisioningProfileReader.runningSealDistribution != nil
            )
            // 启动即创建/更新 Documents/Seal-log.txt，让文件 App 中的 Seal 目录始终可见。
            // 同一构建先加载本版已有日志，再更新可导出的副本。
            Task { await logStore.flush() }
            // 自替换事务与旧版 handoff 共用同一文件路径；新事务存取器在读取时
            // 自动把遗留 handoff 记录迁移成事务，无需保留旧存取器实例。
            let identityReader = AppBundleSigningIdentityReader()
            let transactionStore = SelfReplacementTransactionStore(
                fileURL: sealDirectory.appending(path: "SelfSigningHandoff.json")
            )
            let selfReplacement = SelfReplacementCoordinator(
                store: transactionStore,
                identityReader: identityReader,
                ipaIdentityReader: SignedIPAIdentityReader(bundleReader: identityReader),
                installChannel: installChannel,
                fileStore: fileStore,
                keychain: keychain,
                processID: SelfReplacementProcess.currentID,
                logStore: logStore
            )
            let portalSessionService = ApplePortalSigningService(
                anisetteProvider: anisetteProvider,
                logStore: logStore
            )
            let refreshQueueStore = RefreshQueueStore(
                fileURL: sealDirectory.appending(path: AppConfiguration.Paths.refreshQueueFile)
            )
            let signingCoordinator = SigningCoordinator(
                appStore: appStore,
                accountRepository: accountRepository,
                keychain: keychain,
                fileStore: fileStore,
                installChannel: installChannel,
                portal: portalSessionService,
                logStore: logStore,
                selfReplacement: selfReplacement,
                certificateRecoveryJournal: certificateRecoveryJournal,
                installRecoveryJournal: installRecoveryJournal,
                refreshQueueStore: refreshQueueStore,
                operationCoordinator: operationCoordinator
            )
            let signingHistoryStore = SigningHistoryStore(
                fileURL: sealDirectory.appending(path: AppConfiguration.Paths.signingHistoryFile)
            )
            let notificationScheduler = ExpiryNotificationScheduler()
            let notificationPreferences = NotificationPreferences()
            let renewalCoordinator = RenewalCoordinator(
                appStore: appStore,
                signingCoordinator: signingCoordinator,
                queueStore: refreshQueueStore,
                operationCoordinator: operationCoordinator,
                defaultAccountIDProvider: {
                    let activeID = await signingPreferenceStore.activeAccountID()
                    if let activeID,
                       let accounts = try? await accountRepository.fetchAll(),
                       accounts.contains(where: { $0.id == activeID && AccountAvailabilityPolicy.isSelectable($0) }) {
                        return activeID
                    }
                    if let accounts = try? await accountRepository.fetchAll(),
                       let firstSelectable = accounts.first(where: { AccountAvailabilityPolicy.isSelectable($0) }) {
                        return firstSelectable.id
                    }
                    return nil
                },
                accountsProvider: {
                    (try? await accountRepository.fetchAll()) ?? []
                },
                // 批量续签的逐项成功日志（SEAL-RENEW-020）走这里。
                // 漏传不会编译失败，只会让「批量到底成没成」重新变成日志里的空白 ——
                // 守卫 R12 断言了这个实参存在。
                logStore: logStore
            )
            let appRecordRecovery = AppRecordRecovery(
                appStore: appStore,
                fileStore: fileStore,
                accountsProvider: {
                    (try? await accountRepository.fetchAll()) ?? []
                },
                // 生产路径接上真扫描器。**漏接线不会编译失败**，只会让扫回永远停在
                // `skipped-not-wired`（静默失效）—— 守卫 R80 的 `Scan/wire` 钉住它。
                deviceScanner: deviceInstalledAppScanner,
                installRecoveryJournal: installRecoveryJournal,
                refreshQueueStore: refreshQueueStore,
                logStore: logStore
            )
            let selfAppRegistrarTask: Task<SelfAppRegistrar?, Never> = Task { @MainActor in
                guard let metadata = await SelfAppMetadata.loadCurrentAsync() else { return nil }
                return SelfAppRegistrar(
                    metadata: metadata,
                    appStore: appStore,
                    accountRepository: accountRepository,
                    fileStore: fileStore,
                    selfReplacement: selfReplacement,
                    profileCleaner: DeviceProfileCleaner(
                        readRunningIdentity: {
                            try identityReader.read(bundleURL: Bundle.main.bundleURL)
                        },
                        operationCoordinator: operationCoordinator
                    ),
                    keychain: keychain,
                    logStore: logStore,
                    pendingBatchResultStore: .shared,
                    refreshQueueStore: refreshQueueStore
                )
            }
            // 维护作业：记录恢复 / Seal 自注册 / 孤儿文件清理 / 设备端旧描述文件清理。
            // 通过 MaintenanceGate 只在空闲时运行，永不阻塞用户的前台操作。
            let maintenanceGate = MaintenanceGate(coordinator: operationCoordinator)
            let maintenanceJob = AppMaintenanceJob(
                gate: maintenanceGate,
                appStore: appStore,
                fileStore: fileStore,
                recovery: appRecordRecovery,
                selfAppRegistrarTask: selfAppRegistrarTask,
                logStore: logStore,
                profileSweeper: DeviceProfileCleaner(operationCoordinator: operationCoordinator)
            )

            let appsViewModel = AppsViewModel(
                workflow: workflow,
                appStore: appStore,
                fileStore: fileStore,
                accountRepository: accountRepository,
                keychain: keychain,
                signingCoordinator: signingCoordinator,
                installChannel: installChannel,
                renewalCoordinator: renewalCoordinator,
                logStore: logStore,
                signingHistoryStore: signingHistoryStore,
                notificationScheduler: notificationScheduler,
                notificationPreferences: notificationPreferences,
                backgroundRenewalNotifier: BackgroundRenewalNotifier(),
                signingPreferenceStore: signingPreferenceStore,
                pairingStore: pairingStore,
                operationCoordinator: operationCoordinator,
                installedAppScanner: deviceInstalledAppScanner,
                maintenanceJob: maintenanceJob,
                selfReplacementTransactionStore: transactionStore,
                installRecoveryJournal: installRecoveryJournal
            )
            SealLocalOTAInstaller.shared.onInstallIdentityRecovered = { [weak appsViewModel] in
                appsViewModel?.certificateInstallIdentityDidRecover()
            }
            operationCoordinator.onLeaseReleased = { [weak appsViewModel] in
                appsViewModel?.resumePendingInstalledAppWork()
                appsViewModel?.scheduleAutomaticStorageCleanup()
            }
            maintenanceJob.onWorkEnded = { [weak appsViewModel] in
                appsViewModel?.resumePendingInstalledAppWork()
            }

            let backgroundKeepAlive = BackgroundKeepAliveService(logStore: logStore)
            appsViewModel.onBackgroundWorkActivityChanged = { [weak backgroundKeepAlive] isActive in
                backgroundKeepAlive?.setOperationActive(isActive)
            }
            operationCoordinator.onLeasesChanged = { [weak appsViewModel] in
                appsViewModel?.refreshBackgroundWorkActivity()
                SealPacketTunnelController.shared.workDidChange()
            }

            return AppContainer(
                appsViewModel: appsViewModel,
                settingsViewModel: SettingsViewModel(
                    accountRepository: accountRepository,
                    keychain: keychain,
                    accountClient: AppleAccountClient(
                        anisetteProvider: anisetteProvider,
                        logStore: logStore
                    ),
                    portalSessionService: portalSessionService,
                    pairingStore: pairingStore,
                    installChannel: installChannel,
                    appStore: appStore,
                    fileStore: fileStore,
                    logStore: logStore,
                    signingHistoryStore: signingHistoryStore,
                    notificationScheduler: notificationScheduler,
                    notificationPreferences: notificationPreferences,
                    anisetteEnvironment: anisetteProvider,
                    signingPreferenceStore: signingPreferenceStore,
                    operationCoordinator: operationCoordinator,
                    maintenanceJob: maintenanceJob,
                    installedAppScanner: deviceInstalledAppScanner,
                    selfReplacementStore: transactionStore,
                    certificateRecoveryJournal: certificateRecoveryJournal
                ),
                certificateExportHandler: certificateExportHandler,
                backgroundKeepAlive: backgroundKeepAlive,
                logStore: logStore,
                widgetAppStore: appStore,
                installChannel: installChannel
            )
        } catch {
            let failure = StartupFailurePolicy.failure(for: error)
            return AppContainer(
                appsViewModel: AppsViewModel(startupFailure: failure),
                settingsViewModel: SettingsViewModel(startupFailure: failure),
                certificateExportHandler: CertificateExportHandler(
                    keychain: KeychainVault(),
                    signingPreferenceStore: SigningPreferenceStore()
                ),
                backgroundKeepAlive: BackgroundKeepAliveService(logStore: nil),
                logStore: nil,
                installChannel: nil
            )
        }
    }
    /// Call before constructing the container, which creates this store on a fresh install.
    static func hasExistingAppStore() -> Bool {
        guard let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return false }
        let storeURL = applicationSupport
            .appending(path: AppConfiguration.Paths.applicationSupportSubdirectory, directoryHint: .isDirectory)
            .appending(path: appStoreFilename)
        return FileManager.default.fileExists(atPath: storeURL.path)
    }

    private static let appStoreFilename = "Seal.sqlite"

    private static func makeAppStore(in sealDirectory: URL) throws -> CoreDataAppStore {
        let storeURL = sealDirectory.appending(path: appStoreFilename)
        // 更新后若数据库暂时打不开，保持原文件原位并向启动页报告错误。
        // 把旧库搬走再新建空库会让用户误以为账号和应用记录被更新清空。
        return try CoreDataAppStore(storeURL: storeURL, publishesWidgetSnapshot: true)
    }

}
