import CoreData
import Foundation

actor CoreDataAppStore: AppStore {
    private let context: NSManagedObjectContext
    private var widgetLogStore: SealLogStore?
    private var lastWidgetWarning: String?
    private var lastWidgetWrite: SealWidgetSnapshot.WriteOutcome?
    private var lastWidgetReceipts: [String: SealWidgetSnapshot.TimelineReadReceipt] = [:]
    private var lastWidgetTimelineRequest: Date?
    private var widgetRefresh: Task<Void, Never>?
    private let publishesWidgetSnapshot: Bool

    init(inMemory: Bool) throws {
        guard inMemory else { throw AppStoreError.invalidConfiguration }
        publishesWidgetSnapshot = false
        context = try Self.makeContext(storeType: NSInMemoryStoreType, storeURL: nil)
    }

    init(storeURL: URL, publishesWidgetSnapshot: Bool = false) throws {
        self.publishesWidgetSnapshot = publishesWidgetSnapshot
        context = try Self.makeContext(storeType: NSSQLiteStoreType, storeURL: storeURL)
    }

    func fetchAll() throws -> [AppRecord] {
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(
                entityName: CoreDataModel.appEntityName
            )
            request.sortDescriptors = [
                NSSortDescriptor(key: "importedAt", ascending: false),
                NSSortDescriptor(key: "name", ascending: true)
            ]
            return try context.fetch(request).map(Self.decode)
        }
    }

    func save(_ record: AppRecord) throws {
        let publishes = publishesWidgetSnapshot
        let affectsWidget = try context.performAndWait {
            do {
                let existing = try Self.fetchApp(id: record.id, context: context)
                let previous = publishes && !record.belongsInInstalledList
                    ? existing.flatMap { try? Self.decode($0) } : nil
                let app = existing ?? NSEntityDescription.insertNewObject(
                        forEntityName: CoreDataModel.appEntityName,
                        into: context
                    )
                try Self.write(record, to: app, context: context)

                guard context.hasChanges else { return false }
                try context.save()
                return record.belongsInInstalledList || previous?.belongsInInstalledList == true
            } catch {
                context.rollback()
                throw error
            }
        }
        if affectsWidget { scheduleWidgetRefresh() }
    }

    func replaceImportedApp(_ record: AppRecord) throws -> [AppRecord] {
        try context.performAndWait {
            do {
                let request = NSFetchRequest<NSManagedObject>(
                    entityName: CoreDataModel.appEntityName
                )
                // Importing an IPA must never replace a real installed record.
                // Keep installed / self records separate even when the original Bundle ID matches.
                request.predicate = NSPredicate(
                    format: "originalBundleIdentifier == %@ AND stateRaw IN %@ AND signedIPARelativePath == nil AND isSeal == NO",
                    record.originalBundleIdentifier,
                    Array(AppState.replaceablePendingImportStates).map(\.rawValue)
                )
                let existing = try context.fetch(request)
                let replaced = try existing.map(Self.decode)
                existing.forEach(context.delete)

                let app = NSEntityDescription.insertNewObject(
                    forEntityName: CoreDataModel.appEntityName,
                    into: context
                )
                try Self.write(record, to: app, context: context)

                try context.save()
                return replaced
            } catch {
                context.rollback()
                throw error
            }
        }
    }

    /// 设备已核验新包安装成功后，把新记录转正并移除旧记录。
    /// 两项变更必须由同一个 Core Data save 提交，避免中间态让列表与文件记录错配。
    /// 自替换对账时旧记录可能已被设备扫描清理；此时仍需幂等保存已核验的新记录。
    func commitInstalledReplacement(_ record: AppRecord, replacing replacedID: UUID) throws {
        try context.performAndWait {
            do {
                if record.id != replacedID,
                   let replaced = try Self.fetchApp(id: replacedID, context: context) {
                    context.delete(replaced)
                }
                let replacement = try Self.fetchApp(id: record.id, context: context)
                    ?? NSEntityDescription.insertNewObject(
                        forEntityName: CoreDataModel.appEntityName,
                        into: context
                    )
                try Self.write(record, to: replacement, context: context)
                try context.save()
            } catch {
                context.rollback()
                throw error
            }
        }
        scheduleWidgetRefresh()
    }

    func delete(id: UUID) throws {
        try context.performAndWait {
            do {
                if let app = try Self.fetchApp(id: id, context: context) {
                    context.delete(app)
                    try context.save()
                }
            } catch {
                context.rollback()
                throw error
            }
        }
        scheduleWidgetRefresh()
    }

    func configureWidgetLogging(_ logStore: SealLogStore) {
        widgetLogStore = logStore
    }

    func scheduleWidgetRefresh() {
        guard publishesWidgetSnapshot else { return }
        widgetRefresh?.cancel()
        widgetRefresh = Task {
            do {
                try await Task.sleep(for: .milliseconds(160))
                try Task.checkCancellation()
                let hasWidget = SealWidgetSnapshot.hasWidgetExtension
                let snapshot = SealWidgetPublisher.snapshot(from: try fetchAll())
                let outcome = snapshot.write()
                let receipts = hasWidget ? SealWidgetSnapshot.timelineReadReceipts() : []
                let verifiedReadback = receipts.contains { $0.hasSealRecord == (snapshot.seal != nil) && $0.appCount == snapshot.apps.count }
                if hasWidget, outcome.shouldReload(after: lastWidgetWrite)
                    || (outcome == .unchanged && SealWidgetSnapshot.shouldRetryTimeline(ready: verifiedReadback, lastRequest: lastWidgetTimelineRequest)) {
                    lastWidgetTimelineRequest = .now
                    SealWidgetPublisher.reloadTimelines()
                }
                let logPublication = outcome != lastWidgetWrite || outcome == .stored
                lastWidgetWrite = outcome

                let warning: String?
                switch outcome {
                case .stored, .unchanged:
                    warning = nil
                case .failed:
                    warning = "小组件签名记录写入共享存储失败。"
                case .unavailable:
                    warning = hasWidget
                        ? "小组件共享数据不可用，请核对主应用和小组件最终签名的共同 App Group 或专用钥匙串组。"
                        : "当前 Seal 签名包未包含有效的 SealLiveActivity.appex 小组件扩展。"
                }
                let logWarning = warning != lastWidgetWarning
                lastWidgetWarning = warning
                if logPublication {
                    let selfRecord = snapshot.seal == nil ? "无" : "有"
                    let bundle = Bundle.main
                    let evidence = bundle.bundleIdentifier.flatMap {
                        SealInstalledAppMarker.evidence(for: $0, info: bundle.infoDictionary)
                    }
                    let signingMethod: String
                    switch evidence?.source {
                    case .appleID: signingMethod = "Apple ID"
                    case .importedCertificate: signingMethod = "导入证书"
                    case nil: signingMethod = ProvisioningProfileReader.runningSealDistribution?.title ?? "来源未识别"
                    }
                    try? await widgetLogStore?.append(category: .system, level: .info,
                        message: "小组件数据发布：\(outcome)，Seal 签名来源=\(signingMethod)，Seal 到期记录=\(selfRecord)，其他应用记录=\(snapshot.apps.count)。")
                }
                if logWarning, let warning {
                    try? await widgetLogStore?.append(category: .system, level: .warning, message: warning)
                }
                for receipt in receipts where receipt != lastWidgetReceipts[receipt.kind] {
                    lastWidgetReceipts[receipt.kind] = receipt
                    let selfRecord = receipt.hasSealRecord ? "有" : "无"
                    try? await widgetLogStore?.append(category: .system, level: .info,
                        message: "小组件时间线读回：\(receipt.kind)，版本=\(receipt.version)，Seal 到期记录=\(selfRecord)，其他应用记录=\(receipt.appCount)。")
                }
            } catch is CancellationError {
                return
            } catch {
                try? await widgetLogStore?.append(category: .system, level: .warning,
                    message: "小组件数据发布前未能读取应用记录。")
            }
        }
    }

    private static func makeContext(
        storeType: String,
        storeURL: URL?
    ) throws -> NSManagedObjectContext {
        if storeType == NSSQLiteStoreType, let storeURL {
            try migrateLegacyStoreIfNeeded(at: storeURL)
        }
        let coordinator = NSPersistentStoreCoordinator(
            managedObjectModel: CoreDataModel.make()
        )
        let options: [AnyHashable: Any] = [
            NSMigratePersistentStoresAutomaticallyOption: true,
            NSInferMappingModelAutomaticallyOption: true,
            NSPersistentStoreFileProtectionKey:
                FileProtectionType.completeUntilFirstUserAuthentication
        ]
        try coordinator.addPersistentStore(
            ofType: storeType,
            configurationName: nil,
            at: storeURL,
            options: options
        )

        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.mergePolicy = NSMergePolicy(
            merge: .mergeByPropertyObjectTrumpMergePolicyType
        )
        context.undoManager = nil
        return context
    }

    private static func migrateLegacyStoreIfNeeded(at storeURL: URL) throws {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return }

        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: storeURL,
            options: nil
        )
        let currentModel = CoreDataModel.make()
        if currentModel.isConfiguration(
            withName: nil,
            compatibleWithStoreMetadata: metadata
        ) {
            return
        }

        let candidateLegacyModels = [
            CoreDataModel.makeLegacyV9(),
            CoreDataModel.makeLegacyV8(),
            CoreDataModel.makeLegacyV7(),
            CoreDataModel.makeLegacyV6(),
            CoreDataModel.makeLegacyV5(),
            CoreDataModel.makeLegacyV4(),
            CoreDataModel.makeLegacyV3(),
            CoreDataModel.makeLegacyV2(),
            CoreDataModel.makeLegacyV1()
        ]
        guard let legacyModel = candidateLegacyModels.first(where: {
            $0.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata)
        }) else {
            throw ImportFailure(
                title: "本地数据版本不兼容",
                reason: "请保留当前 Seal，不要卸载或清除数据。",
                recovery: "使用原签名身份和应用标识，覆盖安装上次可用版本或更新版",
                code: "SEAL-APP-006"
            )
        }

        let mapping = try NSMappingModel.inferredMappingModel(
            forSourceModel: legacyModel,
            destinationModel: currentModel
        )
        let migrationID = UUID().uuidString
        let temporaryURL = storeURL.deletingLastPathComponent().appending(
            path: "Seal-Migration-\(migrationID).sqlite"
        )
        let backupURL = storeURL.deletingLastPathComponent().appending(
            path: "Seal-Migration-Backup-\(migrationID).sqlite"
        )
        var preserveBackup = false
        defer {
            removeSQLiteStoreFiles(at: temporaryURL)
            if preserveBackup == false {
                removeSQLiteStoreFiles(at: backupURL)
            }
        }
        try copySQLiteStoreFiles(from: storeURL, to: backupURL)

        let migrationManager = NSMigrationManager(
            sourceModel: legacyModel,
            destinationModel: currentModel
        )
        try migrationManager.migrateStore(
            from: storeURL,
            sourceType: NSSQLiteStoreType,
            options: nil,
            with: mapping,
            toDestinationURL: temporaryURL,
            destinationType: NSSQLiteStoreType,
            destinationOptions: [
                NSPersistentStoreFileProtectionKey:
                    FileProtectionType.completeUntilFirstUserAuthentication
            ]
        )

        let replacementCoordinator = NSPersistentStoreCoordinator(
            managedObjectModel: currentModel
        )
        do {
            try replacementCoordinator.replacePersistentStore(
                at: storeURL,
                destinationOptions: nil,
                withPersistentStoreFrom: temporaryURL,
                sourceOptions: nil,
                ofType: NSSQLiteStoreType
            )
            try validateSQLiteStore(at: storeURL, compatibleWith: currentModel)
        } catch {
            let replacementError = error
            do {
                try restoreSQLiteStoreFiles(from: backupURL, to: storeURL)
            } catch {
                preserveBackup = true
                throw AppStoreError.invalidConfiguration
            }
            do {
                try validateSQLiteStore(at: storeURL, compatibleWith: legacyModel)
            } catch {
                preserveBackup = true
                throw AppStoreError.invalidConfiguration
            }
            throw replacementError
        }
    }

    private static func validateSQLiteStore(
        at storeURL: URL,
        compatibleWith model: NSManagedObjectModel
    ) throws {
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: storeURL,
            options: nil
        )
        guard model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) else {
            throw AppStoreError.invalidConfiguration
        }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: storeURL,
            options: [NSReadOnlyPersistentStoreOption: true]
        )
        try coordinator.remove(store)
    }

    private static func copySQLiteStoreFiles(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let sourceFile = URL(fileURLWithPath: source.path + suffix)
            guard fileManager.fileExists(atPath: sourceFile.path) else { continue }
            let destinationFile = URL(fileURLWithPath: destination.path + suffix)
            if fileManager.fileExists(atPath: destinationFile.path) {
                try fileManager.removeItem(at: destinationFile)
            }
            try fileManager.copyItem(at: sourceFile, to: destinationFile)
        }
    }

    private static func restoreSQLiteStoreFiles(from backup: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let destinationFile = URL(fileURLWithPath: destination.path + suffix)
            if fileManager.fileExists(atPath: destinationFile.path) {
                try fileManager.removeItem(at: destinationFile)
            }
        }
        try copySQLiteStoreFiles(from: backup, to: destination)
    }

    private static func removeSQLiteStoreFiles(at url: URL) {
        let fileManager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let candidate = URL(fileURLWithPath: url.path + suffix)
            try? fileManager.removeItem(at: candidate)
        }
    }

    private static func fetchApp(
        id: UUID,
        context: NSManagedObjectContext
    ) throws -> NSManagedObject? {
        let request = NSFetchRequest<NSManagedObject>(
            entityName: CoreDataModel.appEntityName
        )
        request.predicate = NSPredicate(format: "id == %@", id as NSUUID)
        request.fetchLimit = 1
        return try context.fetch(request).first
    }

    private static func apply(_ record: AppRecord, to object: NSManagedObject) throws {
        object.setValue(record.id, forKey: "id")
        object.setValue(record.originalBundleIdentifier, forKey: "originalBundleIdentifier")
        object.setValue(record.mappedBundleIdentifier, forKey: "mappedBundleIdentifier")
        object.setValue(record.name, forKey: "name")
        object.setValue(record.version, forKey: "version")
        object.setValue(record.buildNumber, forKey: "buildNumber")
        object.setValue(record.size, forKey: "size")
        object.setValue(record.iconRelativePath, forKey: "iconRelativePath")
        object.setValue(record.state.rawValue, forKey: "stateRaw")
        object.setValue(record.expiryDate, forKey: "expiryDate")
        object.setValue(record.accountID, forKey: "accountID")
        object.setValue(record.signingTeamID, forKey: "signingTeamID")
        object.setValue(record.certificateSerialNumber, forKey: "certificateSerialNumber")
        object.setValue(record.signedDeviceIdentifier, forKey: "signedDeviceIdentifier")
        object.setValue(record.provisioningProfileUUID, forKey: "provisioningProfileUUID")
        object.setValue(record.provisioningProfileName, forKey: "provisioningProfileName")
        object.setValue(record.provisioningProfileCreationDate, forKey: "provisioningProfileCreationDate")
        object.setValue(record.provisioningProfileExpirationDate, forKey: "provisioningProfileExpirationDate")
        object.setValue(record.entitlementValidationStatus, forKey: "entitlementValidationStatus")
        object.setValue(record.capabilityValidationStatus, forKey: "capabilityValidationStatus")
        object.setValue(record.lastSignedAt, forKey: "lastSignedAt")
        object.setValue(record.lastInstalledAt, forKey: "lastInstalledAt")
        object.setValue(
            try? JSONEncoder().encode(record.removedExtensionBundleIdentifiers),
            forKey: "removedExtensionBundleIdentifiersData"
        )
        object.setValue(
            try? JSONEncoder().encode(record.signingTargets),
            forKey: "signingTargetsData"
        )
        object.setValue(
            try record.pendingSignedSnapshot.map { try JSONEncoder().encode($0) },
            forKey: "pendingSignedSnapshotData"
        )
        object.setValue(
            try record.installedPluginPaths.map { try JSONEncoder().encode($0) },
            forKey: "installedPluginPathsData"
        )
        object.setValue(record.ipaRelativePath, forKey: "ipaRelativePath")
        object.setValue(record.signedIPARelativePath, forKey: "signedIPARelativePath")
        object.setValue(record.signedIPASHA256, forKey: "signedIPASHA256")
        object.setValue(record.signedArtifactStatus?.rawValue, forKey: "signedArtifactStatusRaw")
        object.setValue(record.appliedMemoryLimitMode, forKey: "appliedMemoryLimitMode")
        object.setValue(record.installedAppMarkerVersion, forKey: "installedAppMarkerVersion")
        object.setValue(record.certificateBundleIDDraft, forKey: "certificateBundleIDDraft")
        object.setValue(record.preferredBundleIdentifier, forKey: "preferredBundleIdentifier")
        object.setValue(record.preferredDisplayName, forKey: "preferredDisplayName")
        object.setValue(record.preferredIconRelativePath, forKey: "preferredIconRelativePath")
        object.setValue(record.lastInstallFailureCode, forKey: "lastInstallFailureCode")
        object.setValue(record.lastInstallFailureReason, forKey: "lastInstallFailureReason")
        object.setValue(record.pendingFileTransactionID, forKey: "pendingFileTransactionID")
        object.setValue(record.hasPendingSelfUpdateSource, forKey: "hasPendingSelfUpdateSource")
        object.setValue(record.pendingUpdateSourceFingerprint, forKey: "pendingUpdateSourceFingerprint")
        object.setValue(record.installedFingerprint, forKey: "installedFingerprint")
        object.setValue(record.needsIPAImport, forKey: "needsIPAImport")
        object.setValue(
            try? JSONEncoder().encode(record.importWarnings),
            forKey: "importWarningsData"
        )
        object.setValue(record.replacesInstalledAppID, forKey: "replacesInstalledAppID")
        object.setValue(record.isSeal, forKey: "isSeal")
        object.setValue(record.isStandaloneSealCopy, forKey: "isStandaloneSealCopy")
        object.setValue(record.isPinned, forKey: "isPinned")
        object.setValue(record.extensionProfileStrategy?.rawValue, forKey: "extensionProfileStrategyRaw")
        object.setValue(record.importedAt, forKey: "importedAt")
    }

    private static func write(
        _ record: AppRecord,
        to app: NSManagedObject,
        context: NSManagedObjectContext
    ) throws {
        try apply(record, to: app)
        let oldExtensions = (app.value(forKey: "extensions") as? NSSet)?
            .allObjects as? [NSManagedObject] ?? []
        oldExtensions.forEach(context.delete)

        for appExtension in record.extensions {
            let object = NSEntityDescription.insertNewObject(
                forEntityName: CoreDataModel.extensionEntityName,
                into: context
            )
            apply(appExtension, to: object)
            object.setValue(app, forKey: "app")
        }
    }

    private static func apply(
        _ record: AppExtensionRecord,
        to object: NSManagedObject
    ) {
        object.setValue(record.id, forKey: "id")
        object.setValue(record.name, forKey: "name")
        object.setValue(record.originalBundleIdentifier, forKey: "originalBundleIdentifier")
        object.setValue(record.mappedBundleIdentifier, forKey: "mappedBundleIdentifier")
        object.setValue(record.kind.rawValue, forKey: "kindRaw")
        object.setValue(record.provisioningProfileUUID, forKey: "provisioningProfileUUID")
        object.setValue(record.provisioningProfileName, forKey: "provisioningProfileName")
        object.setValue(record.provisioningProfileExpirationDate, forKey: "provisioningProfileExpirationDate")
        object.setValue(record.certificateSerialNumber, forKey: "certificateSerialNumber")
    }

    private static func decode(_ object: NSManagedObject) throws -> AppRecord {
        guard let id = object.value(forKey: "id") as? UUID,
              let originalBundleIdentifier = object.value(
                forKey: "originalBundleIdentifier"
              ) as? String,
              let name = object.value(forKey: "name") as? String,
              let version = object.value(forKey: "version") as? String,
              let buildNumber = object.value(forKey: "buildNumber") as? String,
              let stateRaw = object.value(forKey: "stateRaw") as? String,
              let state = AppState(rawValue: stateRaw),
              let ipaRelativePath = object.value(forKey: "ipaRelativePath") as? String,
              let importedAt = object.value(forKey: "importedAt") as? Date else {
            throw AppStoreError.corruptRecord
        }

        let extensionObjects = (object.value(forKey: "extensions") as? NSSet)?
            .allObjects as? [NSManagedObject] ?? []
        let appExtensions = try extensionObjects
            .map(Self.decodeExtension)
            .sorted { first, second in
                if first.name == second.name {
                    return first.id.uuidString < second.id.uuidString
                }
                return first.name < second.name
            }

        let pendingSignedSnapshot: PendingSignedSnapshot?
        if let data = object.value(forKey: "pendingSignedSnapshotData") as? Data {
            do {
                pendingSignedSnapshot = try JSONDecoder().decode(
                    PendingSignedSnapshot.self,
                    from: data
                )
            } catch {
                throw AppStoreError.corruptRecord
            }
        } else {
            pendingSignedSnapshot = nil
        }

        let record = AppRecord(
            id: id,
            originalBundleIdentifier: originalBundleIdentifier,
            mappedBundleIdentifier: object.value(forKey: "mappedBundleIdentifier") as? String,
            name: name,
            version: version,
            buildNumber: buildNumber,
            size: (object.value(forKey: "size") as? NSNumber)?.int64Value ?? 0,
            iconRelativePath: object.value(forKey: "iconRelativePath") as? String,
            state: state,
            expiryDate: object.value(forKey: "expiryDate") as? Date,
            accountID: object.value(forKey: "accountID") as? UUID,
            signingTeamID: object.value(forKey: "signingTeamID") as? String,
            certificateSerialNumber: object.value(forKey: "certificateSerialNumber") as? String,
            signedDeviceIdentifier: object.value(forKey: "signedDeviceIdentifier") as? String,
            provisioningProfileUUID: object.value(forKey: "provisioningProfileUUID") as? String,
            provisioningProfileName: object.value(forKey: "provisioningProfileName") as? String,
            provisioningProfileCreationDate: object.value(forKey: "provisioningProfileCreationDate") as? Date,
            provisioningProfileExpirationDate: object.value(forKey: "provisioningProfileExpirationDate") as? Date,
            entitlementValidationStatus: object.value(forKey: "entitlementValidationStatus") as? String,
            capabilityValidationStatus: object.value(forKey: "capabilityValidationStatus") as? String,
            lastSignedAt: object.value(forKey: "lastSignedAt") as? Date,
            lastInstalledAt: object.value(forKey: "lastInstalledAt") as? Date,
            removedExtensionBundleIdentifiers: Self.decodeStringArray(
                object.value(forKey: "removedExtensionBundleIdentifiersData") as? Data
            ),
            signingTargets: Self.decodeSigningTargets(
                object.value(forKey: "signingTargetsData") as? Data
            ),
            ipaRelativePath: ipaRelativePath,
            signedIPARelativePath: object.value(forKey: "signedIPARelativePath") as? String,
            signedIPASHA256: object.value(forKey: "signedIPASHA256") as? String,
            signedArtifactStatus: (object.value(forKey: "signedArtifactStatusRaw") as? String)
                .flatMap(SignedArtifactStatus.init(rawValue:)),
            appliedMemoryLimitMode: (object.value(forKey: "appliedMemoryLimitMode") as? NSNumber)?.intValue,
            installedAppMarkerVersion: (object.value(forKey: "installedAppMarkerVersion") as? NSNumber)?.intValue,
            preferredBundleIdentifier: object.value(forKey: "preferredBundleIdentifier") as? String,
            certificateBundleIDDraft: object.value(forKey: "certificateBundleIDDraft") as? String,
            preferredDisplayName: object.value(forKey: "preferredDisplayName") as? String,
            preferredIconRelativePath: object.value(forKey: "preferredIconRelativePath") as? String,
            lastInstallFailureCode: object.value(forKey: "lastInstallFailureCode") as? String,
            lastInstallFailureReason: object.value(forKey: "lastInstallFailureReason") as? String,
            pendingFileTransactionID: object.value(forKey: "pendingFileTransactionID") as? UUID,
            hasPendingSelfUpdateSource: (object.value(
                forKey: "hasPendingSelfUpdateSource"
            ) as? NSNumber)?.boolValue ?? false,
            pendingUpdateSourceFingerprint: object.value(
                forKey: "pendingUpdateSourceFingerprint"
            ) as? String,
            installedFingerprint: object.value(forKey: "installedFingerprint") as? String,
            needsIPAImport: (object.value(forKey: "needsIPAImport") as? NSNumber)?.boolValue ?? false,
            isSeal: (object.value(forKey: "isSeal") as? NSNumber)?.boolValue ?? false,
            isStandaloneSealCopy: (object.value(forKey: "isStandaloneSealCopy") as? NSNumber)?.boolValue ?? false,
            isPinned: (object.value(forKey: "isPinned") as? NSNumber)?.boolValue ?? false,
            importedAt: importedAt,
            extensions: appExtensions,
            importWarnings: Self.decodeStringArray(
                object.value(forKey: "importWarningsData") as? Data
            ),
            extensionProfileStrategy: (object.value(
                forKey: "extensionProfileStrategyRaw"
            ) as? String).flatMap(AppExtensionProfileStrategy.init(rawValue:)),
            pendingSignedSnapshot: pendingSignedSnapshot
        )
        var mutableRecord = record
        if let data = object.value(forKey: "installedPluginPathsData") as? Data {
            mutableRecord.installedPluginPaths = try? JSONDecoder().decode([String].self, from: data)
        }
        mutableRecord.replacesInstalledAppID = object.value(forKey: "replacesInstalledAppID") as? UUID
        return mutableRecord
    }

    private static func decodeExtension(
        _ object: NSManagedObject
    ) throws -> AppExtensionRecord {
        guard let id = object.value(forKey: "id") as? UUID,
              let name = object.value(forKey: "name") as? String,
              let originalBundleIdentifier = object.value(
                forKey: "originalBundleIdentifier"
              ) as? String,
              let kindRaw = object.value(forKey: "kindRaw") as? String,
              let kind = AppExtensionKind(rawValue: kindRaw) else {
            throw AppStoreError.corruptRecord
        }

        return AppExtensionRecord(
            id: id,
            name: name,
            originalBundleIdentifier: originalBundleIdentifier,
            mappedBundleIdentifier: object.value(forKey: "mappedBundleIdentifier") as? String,
            kind: kind,
            provisioningProfileUUID: object.value(forKey: "provisioningProfileUUID") as? String,
            provisioningProfileName: object.value(forKey: "provisioningProfileName") as? String,
            provisioningProfileExpirationDate: object.value(forKey: "provisioningProfileExpirationDate") as? Date,
            certificateSerialNumber: object.value(forKey: "certificateSerialNumber") as? String
        )
    }

    private static func decodeStringArray(_ data: Data?) -> [String] {
        guard let data else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    private static func decodeSigningTargets(_ data: Data?) -> [SigningTargetRecord] {
        guard let data else { return [] }
        return (try? JSONDecoder().decode([SigningTargetRecord].self, from: data)) ?? []
    }
}
