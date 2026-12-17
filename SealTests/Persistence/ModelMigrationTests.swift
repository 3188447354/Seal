import CoreData
import Foundation
import Testing
@testable import Seal

struct ModelMigrationTests {
    @Test
    func accountWithoutSelectedCertificateStillDecodes() throws {
        let account = AppleAccountRecord(
            maskedEmail: "s***@example.com",
            accountIdentifier: "account",
            teamID: "TEAMID",
            teamName: "Personal Team",
            certificateSerialNumber: "SERIAL",
            lastVerifiedAt: Date(timeIntervalSince1970: 100)
        )

        let legacyData = try removingKey(
            "selectedCertificateSerialNumber",
            from: JSONEncoder().encode(account)
        )
        let decoded = try JSONDecoder().decode(
            AppleAccountRecord.self,
            from: legacyData
        )

        #expect(decoded.certificateSerialNumber == "SERIAL")
        #expect(decoded.selectedCertificateSerialNumber == nil)
    }

    @Test
    func appWithoutCertificateSerialStillDecodes() throws {
        let app = AppRecord(
            originalBundleIdentifier: "com.example.app",
            name: "Example",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            accountID: UUID(),
            ipaRelativePath: "Apps/example.ipa",
            importedAt: Date(timeIntervalSince1970: 100)
        )

        let legacyData = try removingKey(
            "certificateSerialNumber",
            from: JSONEncoder().encode(app)
        )
        let decoded = try JSONDecoder().decode(AppRecord.self, from: legacyData)

        #expect(decoded.certificateSerialNumber == nil)
        #expect(decoded.state == .installed)
    }


    @Test
    func legacyCoreDataStoreMigratesWithoutLosingApps() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "SealLegacyMigration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appending(path: "Seal.sqlite")
        let legacyModel = CoreDataModel.makeLegacyV1()
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: legacyModel)
        _ = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: storeURL,
            options: nil
        )
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let object = NSEntityDescription.insertNewObject(
                forEntityName: CoreDataModel.appEntityName,
                into: context
            )
            object.setValue(UUID(), forKey: "id")
            object.setValue("com.example.legacy", forKey: "originalBundleIdentifier")
            object.setValue("Legacy", forKey: "name")
            object.setValue("1.0", forKey: "version")
            object.setValue("1", forKey: "buildNumber")
            object.setValue(Int64(1_024), forKey: "size")
            object.setValue(AppState.imported.rawValue, forKey: "stateRaw")
            object.setValue("Apps/legacy/Original.ipa", forKey: "ipaRelativePath")
            object.setValue(false, forKey: "isSeal")
            object.setValue(false, forKey: "isPinned")
            object.setValue(Date(timeIntervalSince1970: 100), forKey: "importedAt")
            try context.save()
        }
        if let store = coordinator.persistentStores.first {
            try coordinator.remove(store)
        }

        let migratedStore = try CoreDataAppStore(storeURL: storeURL)
        let records = try await migratedStore.fetchAll()
        let record = try #require(records.first)
        #expect(record.originalBundleIdentifier == "com.example.legacy")
        #expect(record.signingTeamID == nil)
        #expect(record.signingTargets.isEmpty)
        #expect(record.removedExtensionBundleIdentifiers.isEmpty)
        let migrationBackups = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.hasPrefix("Seal-Migration-Backup-") }
        #expect(migrationBackups.isEmpty)
    }

    @Test
    func previousCurrentStoreMigratesRecoveryMetadataFields() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "SealRecoveryMetadataMigration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appending(path: "Seal.sqlite")
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: CoreDataModel.makeLegacyV5())
        _ = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: storeURL,
            options: nil
        )
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let object = NSEntityDescription.insertNewObject(
                forEntityName: CoreDataModel.appEntityName,
                into: context
            )
            object.setValue(UUID(), forKey: "id")
            object.setValue("com.example.recovered", forKey: "originalBundleIdentifier")
            object.setValue("Recovered", forKey: "name")
            object.setValue("1.0", forKey: "version")
            object.setValue("1", forKey: "buildNumber")
            object.setValue(Int64(1_024), forKey: "size")
            object.setValue(AppState.installed.rawValue, forKey: "stateRaw")
            object.setValue("Apps/recovered/Original.ipa", forKey: "ipaRelativePath")
            object.setValue(false, forKey: "isSeal")
            object.setValue(false, forKey: "isPinned")
            object.setValue(Date(timeIntervalSince1970: 100), forKey: "importedAt")
            try context.save()
        }
        if let store = coordinator.persistentStores.first {
            try coordinator.remove(store)
        }

        let migratedStore = try CoreDataAppStore(storeURL: storeURL)
        let record = try #require(try await migratedStore.fetchAll().first)
        #expect(record.originalBundleIdentifier == "com.example.recovered")
        #expect(record.needsIPAImport == false)
        #expect(record.installedFingerprint == nil)
        #expect(record.importWarnings.isEmpty)
    }

    @Test
    func previousCurrentCoreDataStoreMigratesNewSignedArtifactAndTransactionFields() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "SealLegacyV2Migration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appending(path: "Seal.sqlite")
        let legacyModel = CoreDataModel.makeLegacyV2()
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: legacyModel)
        _ = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: storeURL,
            options: nil
        )
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let object = NSEntityDescription.insertNewObject(
                forEntityName: CoreDataModel.appEntityName,
                into: context
            )
            object.setValue(UUID(), forKey: "id")
            object.setValue("com.example.v2", forKey: "originalBundleIdentifier")
            object.setValue("com.example.v2.seal", forKey: "mappedBundleIdentifier")
            object.setValue("V2", forKey: "name")
            object.setValue("1.0", forKey: "version")
            object.setValue("1", forKey: "buildNumber")
            object.setValue(Int64(2_048), forKey: "size")
            object.setValue(AppState.installed.rawValue, forKey: "stateRaw")
            object.setValue("Apps/v2/Original.ipa", forKey: "ipaRelativePath")
            object.setValue("Apps/v2/Signed.ipa", forKey: "signedIPARelativePath")
            object.setValue(false, forKey: "isSeal")
            object.setValue(false, forKey: "isPinned")
            object.setValue(Date(timeIntervalSince1970: 200), forKey: "importedAt")
            try context.save()
        }
        if let store = coordinator.persistentStores.first {
            try coordinator.remove(store)
        }

        let migratedStore = try CoreDataAppStore(storeURL: storeURL)
        let record = try #require(try await migratedStore.fetchAll().first)
        #expect(record.originalBundleIdentifier == "com.example.v2")
        #expect(record.mappedBundleIdentifier == "com.example.v2.seal")
        #expect(record.signedIPARelativePath == "Apps/v2/Signed.ipa")
        #expect(record.signedIPASHA256 == nil)
        #expect(record.signedArtifactStatus == nil)
        #expect(record.pendingFileTransactionID == nil)
        #expect(record.pendingSignedSnapshot == nil)
        #expect(record.preferredDisplayName == nil)
        #expect(record.preferredIconRelativePath == nil)
    }

    @Test
    func previousCurrentCoreDataStoreMigratesPendingSnapshotField() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "SealLegacyV3Migration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appending(path: "Seal.sqlite")
        let legacyModel = CoreDataModel.makeLegacyV3()
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: legacyModel)
        _ = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: storeURL,
            options: nil
        )
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let object = NSEntityDescription.insertNewObject(
                forEntityName: CoreDataModel.appEntityName,
                into: context
            )
            object.setValue(UUID(), forKey: "id")
            object.setValue("com.example.v3", forKey: "originalBundleIdentifier")
            object.setValue("V3", forKey: "name")
            object.setValue("1.0", forKey: "version")
            object.setValue("1", forKey: "buildNumber")
            object.setValue(Int64(2_048), forKey: "size")
            object.setValue(AppState.installed.rawValue, forKey: "stateRaw")
            object.setValue("Apps/v3/Original.ipa", forKey: "ipaRelativePath")
            object.setValue("Apps/v3/Signed.ipa", forKey: "signedIPARelativePath")
            object.setValue("AABBCC", forKey: "signedIPASHA256")
            object.setValue(false, forKey: "isSeal")
            object.setValue(false, forKey: "isPinned")
            object.setValue(Date(timeIntervalSince1970: 300), forKey: "importedAt")
            try context.save()
        }
        if let store = coordinator.persistentStores.first {
            try coordinator.remove(store)
        }

        let migratedStore = try CoreDataAppStore(storeURL: storeURL)
        let record = try #require(try await migratedStore.fetchAll().first)
        #expect(record.originalBundleIdentifier == "com.example.v3")
        #expect(record.signedIPARelativePath == "Apps/v3/Signed.ipa")
        #expect(record.signedIPASHA256 == "AABBCC")
        #expect(record.pendingSignedSnapshot == nil)
    }

    @Test
    func legacyAppJSONDefaultsNewCollections() throws {
        let app = AppRecord(
            originalBundleIdentifier: "com.example.legacy-json",
            name: "Legacy JSON",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .imported,
            ipaRelativePath: "Apps/legacy-json.ipa",
            importedAt: Date(timeIntervalSince1970: 100)
        )
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(app)) as? [String: Any]
        )
        object.removeValue(forKey: "removedExtensionBundleIdentifiers")
        object.removeValue(forKey: "signingTargets")
        let decoded = try JSONDecoder().decode(
            AppRecord.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(decoded.removedExtensionBundleIdentifiers.isEmpty)
        #expect(decoded.signingTargets.isEmpty)
    }

    private func removingKey(_ key: String, from data: Data) throws -> Data {
        var object = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        object.removeValue(forKey: key)
        return try JSONSerialization.data(withJSONObject: object)
    }
}

extension ModelMigrationTests {
    @Test
    func certificateDraftSurvivesReloadWithoutChangingAppleIDTarget() async throws {
        let store = try CoreDataAppStore(inMemory: true)
        var record = AppRecord(originalBundleIdentifier: "org.example.app", name: "Demo",
            version: "1", buildNumber: "1", size: 1, state: .preflightPassed,
            ipaRelativePath: "Apps/demo.ipa", preferredBundleIdentifier: "org.example.apple",
            isSeal: false, importedAt: Date())
        let legacy = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(AppRecord.self, from: legacy).certificateBundleIDDraft == nil)
        record.certificateBundleIDDraft = "org.example.🌙"
        try await store.save(record)
        let records = try await store.fetchAll()
        let restored = try #require(records.first)
        #expect(restored.certificateBundleIDDraft == "org.example.🌙")
        #expect(try BundleIDPolicy.targetBundleIdentifier(for: restored) == "org.example.apple")
        #expect(restored.mappedBundleIdentifier == nil)
        #expect(restored.accountID == nil)
    }
}
