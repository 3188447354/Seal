import CryptoKit
import Foundation

actor PairingStore {
    struct PickedFile: Sendable {
        fileprivate let data: Data
        fileprivate let filename: String
    }

    private struct ValidationMetadata: Codable, Sendable {
        let status: PairingValidationStatus
        let validatedDeviceIdentifier: String?
        let validatedAt: Date?
        var credentialDigest: Data? = nil
        var prefersLockdownForInstallation: Bool? = nil
    }

    private static let maximumFileSize = 5 * 1_024 * 1_024
    private let fileURL: URL
    private let metadataURL: URL
    private let backupURL: URL
    private let backupMetadataURL: URL
    private let fileProtector: any FileProtecting

    init(
        fileURL: URL,
        fileProtector: any FileProtecting = CompleteFileProtector()
    ) {
        self.fileURL = fileURL
        self.metadataURL = fileURL.appendingPathExtension("validation.json")
        self.backupURL = fileURL.appendingPathExtension("backup")
        self.backupMetadataURL = fileURL.appendingPathExtension("backup.validation.json")
        self.fileProtector = fileProtector
    }

    static func readPickedFile(at sourceURL: URL) throws -> PickedFile {
        let data = try readImportFile(at: sourceURL, fromDocumentPicker: true)
        return PickedFile(data: data, filename: sourceURL.lastPathComponent)
    }

    func importFile(at sourceURL: URL) throws -> PairingRecord {
        let data = try Self.readImportFile(at: sourceURL, fromDocumentPicker: false)
        return try importData(data, filename: sourceURL.lastPathComponent)
    }

    func importPickedFile(_ pickedFile: PickedFile) throws -> PairingRecord {
        try importData(pickedFile.data, filename: pickedFile.filename)
    }

    private func importData(_ data: Data, filename: String) throws -> PairingRecord {

        // 同时支持 plist（iOS 17- Lockdown）和 JSON（iOS 17+ RemotePairing）解析
        let dictionary = try Self.parseImportedDictionary(from: data, filename: filename)
        let inspection = try Self.inspect(dictionary)

        // Normalize external exports to the field names understood by the device transport.
        let exportDictionary: [String: Any]
        if inspection.isRemote {
            guard let normalizedRemote = Self.normalizedRemotePairingDictionary(dictionary) else {
                throw Self.invalidFailure
            }
            // iLoader exports both protocols in one plist. Keep complete Lockdown
            // material so the same authorized device can be checked on either route.
            exportDictionary = (Self.lockdownFallbackDictionary(dictionary) ?? [:])
                .merging(normalizedRemote) { _, remote in remote }
        } else {
            exportDictionary = dictionary
        }

        // 统一转成 XML plist 保存，确保 minimuxer 能识别配对文件格式
        let normalized = try PropertyListSerialization.data(
            fromPropertyList: exportDictionary,
            format: .xml,
            options: 0
        )
        if (try? Data(contentsOf: fileURL)) == normalized,
           let existing = try current(), existing.isPaired {
            return existing
        }
        let hadExistingPairing = FileManager.default.fileExists(atPath: fileURL.path)
        try backupCurrentIfNeeded()
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        do {
            try normalized.write(to: fileURL, options: .atomic)
            try fileProtector.protect(fileURL)
            try saveMetadata(
                ValidationMetadata(
                    status: .unverified,
                    validatedDeviceIdentifier: nil,
                    validatedAt: nil
                )
            )
        } catch {
            if hadExistingPairing {
                _ = try? restoreBackupIfPresent()
            } else {
                try? removeCurrentFilesAfterFailedInitialImport()
            }
            throw error
        }

        return PairingRecord(
            deviceIdentifier: inspection.udid,
            isRemotePairing: inspection.isRemote,
            validationStatus: .unverified
        )
    }

    private static func readImportFile(at sourceURL: URL, fromDocumentPicker: Bool) throws -> Data {
        func read(_ url: URL) throws -> Data {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let data = try file.read(upToCount: maximumFileSize + 1),
                  !data.isEmpty, data.count <= maximumFileSize else {
                throw invalidFailure
            }
            return data
        }

        do {
            guard fromDocumentPicker else { return try read(sourceURL) }
            let hasScope = sourceURL.startAccessingSecurityScopedResource()
            defer { if hasScope { sourceURL.stopAccessingSecurityScopedResource() } }

            var coordinationError: NSError?
            var result: Result<Data, Error>?
            NSFileCoordinator().coordinate(readingItemAt: sourceURL, options: [], error: &coordinationError) { url in
                result = Result { try read(url) }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw unreadableImportFailure }
            return try result.get()
        } catch let failure as ImportFailure {
            throw failure
        } catch {
            throw unreadableImportFailure
        }
    }

    func current() throws -> PairingRecord? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let credential = try Data(contentsOf: fileURL)
        let inspection = try Self.inspect(Self.parseDictionary(from: credential))
        let metadata = try? loadMetadata(for: credential, deviceIdentifier: inspection.udid)
        let storedStatus = metadata?.status ?? .unverified
        let status: PairingValidationStatus = storedStatus == .validating ? .unverified : storedStatus
        return PairingRecord(
            deviceIdentifier: inspection.udid,
            isRemotePairing: inspection.isRemote,
            validationStatus: status,
            validatedDeviceIdentifier: metadata?.validatedDeviceIdentifier,
            validatedAt: metadata?.validatedAt
        )
    }

    /// Returns the app-private Remote Pairing file used by StikJIT. Validate the
    /// stored material again at the point of use so a stale Lockdown file or a
    /// damaged pairing export cannot be passed into the JIT framework.
    func remotePairingFileURLForJIT() throws -> URL {
        guard FileManager.default.isReadableFile(atPath: fileURL.path) else {
            throw NSError(
                domain: "Seal.PairingStore.JIT",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "没有可读取的设备配对文件"]
            )
        }
        let dictionary = try dictionary()
        let inspection = try Self.inspect(dictionary)
        guard inspection.isRemote,
              Self.normalizedRemotePairingDictionary(dictionary) != nil else {
            throw NSError(
                domain: "Seal.PairingStore.JIT",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "当前配对文件不是有效的 Remote Pairing 文件"]
            )
        }
        return fileURL
    }

    func markValidated(
        deviceIdentifier: String,
        matchingCredentials expectedCredentials: String? = nil
    ) throws -> PairingRecord {
        if let expectedCredentials, try contents() != expectedCredentials {
            throw CancellationError()
        }
        let credential = try Data(contentsOf: fileURL)
        let inspection = try Self.inspect(Self.parseDictionary(from: credential))
        let existingMetadata = try? loadMetadata(for: credential, deviceIdentifier: inspection.udid)

        // First successful validation establishes the persistent device binding.
        // Runtime reachability, tunnel state, or a later probe must not rewrite
        // that binding unless the user explicitly imports a new pairing file.
        if let existingMetadata,
           existingMetadata.status == .verified || existingMetadata.status == .credentialsRejected,
           let boundDeviceIdentifier = existingMetadata.validatedDeviceIdentifier,
           boundDeviceIdentifier.isEmpty == false {
            if !PairingDeviceIdentity.matches(boundDeviceIdentifier, deviceIdentifier) {
                throw Self.mismatchFailure(
                    fileUDID: boundDeviceIdentifier,
                    connectedUDID: deviceIdentifier
                )
            }
            var validatedAt = existingMetadata.validatedAt
            if existingMetadata.status == .credentialsRejected {
                validatedAt = Date()
                try saveMetadata(ValidationMetadata(
                    status: .verified, validatedDeviceIdentifier: boundDeviceIdentifier, validatedAt: validatedAt,
                    prefersLockdownForInstallation: existingMetadata.prefersLockdownForInstallation
                ))
                try? discardBackup()
            }
            return PairingRecord(
                deviceIdentifier: inspection.udid,
                isRemotePairing: inspection.isRemote,
                validationStatus: .verified,
                validatedDeviceIdentifier: boundDeviceIdentifier,
                validatedAt: validatedAt
            )
        }

        if let fileUDID = inspection.udid,
           !PairingDeviceIdentity.matches(fileUDID, deviceIdentifier) {
            try saveMetadata(
                ValidationMetadata(
                    status: .deviceMismatch,
                    validatedDeviceIdentifier: nil,
                    validatedAt: Date()
                )
            )
            throw Self.mismatchFailure(fileUDID: fileUDID, connectedUDID: deviceIdentifier)
        }

        let metadata = ValidationMetadata(
            status: .verified,
            validatedDeviceIdentifier: deviceIdentifier,
            validatedAt: Date(),
            prefersLockdownForInstallation: existingMetadata?.prefersLockdownForInstallation
        )
        try saveMetadata(metadata)
        try? discardBackup()
        return PairingRecord(
            deviceIdentifier: inspection.udid,
            isRemotePairing: inspection.isRemote,
            validationStatus: .verified,
            validatedDeviceIdentifier: deviceIdentifier,
            validatedAt: metadata.validatedAt
        )
    }

    func markValidating() throws -> PairingRecord {
        try updateValidationStatus(.validating)
    }

    func markPendingValidation() throws -> PairingRecord {
        try updateValidationStatus(.unverified)
    }

    /// Ignore a result from a connection that used credentials subsequently replaced by an import.
    func recordExplicitRejection(for pairingContents: String) throws {
        guard try contents() == pairingContents, let current = try current(),
              current.validationStatus != .credentialsRejected else { return }
        try saveMetadata(ValidationMetadata(
            status: .credentialsRejected,
            validatedDeviceIdentifier: current.effectiveDeviceIdentifier,
            validatedAt: current.validatedAt
        ))
    }

    func restoreVerificationIfRejected(for pairingContents: String, deviceIdentifier: String) throws {
        guard try contents() == pairingContents, try current()?.validationStatus == .credentialsRejected else { return }
        _ = try markValidated(deviceIdentifier: deviceIdentifier)
    }

    private func updateValidationStatus(
        _ status: PairingValidationStatus
    ) throws -> PairingRecord {
        let credential = try Data(contentsOf: fileURL)
        let inspection = try Self.inspect(Self.parseDictionary(from: credential))

        // Validating/pending are runtime states. They cannot downgrade a pairing
        // relationship that has already been proven for this app installation.
        let existingMetadata = try? loadMetadata(for: credential, deviceIdentifier: inspection.udid)
        if let existingMetadata,
           [.verified, .credentialsRejected, .deviceMismatch].contains(existingMetadata.status) {
            return PairingRecord(
                deviceIdentifier: inspection.udid,
                isRemotePairing: inspection.isRemote,
                validationStatus: existingMetadata.status,
                validatedDeviceIdentifier: existingMetadata.validatedDeviceIdentifier,
                validatedAt: existingMetadata.validatedAt
            )
        }

        let metadata = ValidationMetadata(
            status: status,
            validatedDeviceIdentifier: nil,
            validatedAt: nil,
            prefersLockdownForInstallation: existingMetadata?.prefersLockdownForInstallation
        )
        try saveMetadata(metadata)
        return PairingRecord(
            deviceIdentifier: inspection.udid,
            isRemotePairing: inspection.isRemote,
            validationStatus: status
        )
    }

    func contents() throws -> String {
        let data = try Data(contentsOf: fileURL)
        // 先尝试直接 UTF-8 解码（XML plist / JSON 都是文本）
        if let string = String(data: data, encoding: .utf8) {
            return string
        }
        // 二进制 plist 需要转成 XML 文本后再返回给 minimuxer
        if let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ), let xmlData = try? PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        ), let string = String(data: xmlData, encoding: .utf8) {
            return string
        }
        throw Self.invalidFailure
    }

    func lockdownFallbackContents() throws -> String? {
        let raw = try dictionary()
        guard raw["private_key"] is Data, let lockdown = Self.lockdownFallbackDictionary(raw) else { return nil }
        let xml = try PropertyListSerialization.data(fromPropertyList: lockdown, format: .xml, options: 0)
        return String(data: xml, encoding: .utf8)
    }

    func installationLockdownFallback(matchingCredentials expectedCredentials: String) throws -> (contents: String, preferred: Bool)? {
        guard try contents() == expectedCredentials, let lockdown = try lockdownFallbackContents() else { return nil }
        let metadata = try? loadMetadata(for: Data(expectedCredentials.utf8), deviceIdentifier: nil)
        return (lockdown, metadata?.prefersLockdownForInstallation == true)
    }

    func rememberInstallationTransport(usedLockdownFallback: Bool, matchingCredentials expectedCredentials: String) throws {
        guard try contents() == expectedCredentials,
              var metadata = try? loadMetadata(for: Data(expectedCredentials.utf8), deviceIdentifier: nil),
              (metadata.prefersLockdownForInstallation == true) != usedLockdownFallback else { return }
        metadata.prefersLockdownForInstallation = usedLockdownFallback ? true : nil
        try saveMetadata(metadata)
    }

    /// 导出的仅是已经被 Seal 归一化并再次通过结构校验的配对凭据；验证状态等本机元数据不导出。
    func exportData() throws -> Data {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw Self.exportUnavailableFailure
        }
        let data = try Data(contentsOf: fileURL)
        guard data.isEmpty == false, data.count <= Self.maximumFileSize else {
            throw Self.invalidFailure
        }
        let dictionary = try Self.parseDictionary(from: data)
        _ = try Self.inspect(dictionary)
        return try PropertyListSerialization.data(
            fromPropertyList: dictionary,
            format: .xml,
            options: 0
        )
    }

    func remove() throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        if FileManager.default.fileExists(atPath: metadataURL.path) {
            try FileManager.default.removeItem(at: metadataURL)
        }
        try discardBackup()
    }

    func restoreBackupIfPresent() throws -> PairingRecord? {
        guard FileManager.default.fileExists(atPath: backupURL.path) else { return nil }
        let data = try Data(contentsOf: backupURL)
        let inspection = try Self.inspect(Self.parseDictionary(from: data))
        let metadata = try? loadMetadata(
            for: data, deviceIdentifier: inspection.udid, fromBackup: true
        )
        try data.write(to: fileURL, options: .atomic)
        try fileProtector.protect(fileURL)
        if let metadata {
            try saveMetadata(metadata)
        } else if FileManager.default.fileExists(atPath: metadataURL.path) {
            try FileManager.default.removeItem(at: metadataURL)
        }
        // A failed backup cleanup must not undo a completed restore.
        try? discardBackup()
        return try current()
    }

    private func backupCurrentIfNeeded() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let data = try Data(contentsOf: fileURL)
        guard let inspection = try? Self.inspect(Self.parseDictionary(from: data)) else { return }
        let metadata = try? loadMetadata(for: data, deviceIdentifier: inspection.udid)
        if FileManager.default.fileExists(atPath: backupURL.path) {
            // Keep the last verified version across a series of unsuccessful imports.
            guard metadata?.status == .verified else { return }
        }
        if let metadata {
            let encoded = try JSONEncoder().encode(metadata)
            try encoded.write(to: backupMetadataURL, options: .atomic)
            try fileProtector.protect(backupMetadataURL)
        } else if FileManager.default.fileExists(atPath: backupMetadataURL.path) {
            try FileManager.default.removeItem(at: backupMetadataURL)
        }
        try data.write(to: backupURL, options: .atomic)
        try fileProtector.protect(backupURL)
    }

    private func removeCurrentFilesAfterFailedInitialImport() throws {
        for url in [fileURL, metadataURL, backupURL, backupMetadataURL]
        where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func discardBackup() throws {
        for url in [backupURL, backupMetadataURL] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func dictionary() throws -> [String: Any] {
        let data = try Data(contentsOf: fileURL)
        return try Self.parseDictionary(from: data)
    }

    // MARK: - RemotePairing 多来源归一化

    /// 保留设备绑定和可选的发现密钥，归一 RemotePairing 的字段名与字节格式。
    static func normalizedRemotePairingDictionary(_ raw: [String: Any]) -> [String: Any]? {
        guard let publicKey = firstValueRecursive(in: raw, keys: Self.remotePublicKeyKeys)
                .flatMap(Self.coerceKeyData),
              let privateKey = firstValueRecursive(in: raw, keys: Self.remotePrivateKeyKeys)
                .flatMap(Self.coerceKeyData),
              let identifier = firstValueRecursive(in: raw, keys: Self.remoteIdentifierKeys)
                .flatMap(Self.coerceIdentifier) else {
            return nil
        }

        var result: [String: Any] = [
            "public_key": publicKey,
            "private_key": privateKey,
            "identifier": identifier
        ]
        if let udid = firstStringRecursive(in: raw, keys: Self.deviceIdentifierKeys) {
            result["UDID"] = udid
        }
        if let discoveryKey = firstValueRecursive(in: raw, keys: ["alt_irk", "altIRK", "altIrk"]),
           let keyData = Self.coerceKeyData(discoveryKey, byteCount: 16) {
            result["alt_irk"] = keyData
        }
        return result
    }

    private static let remotePublicKeyKeys = ["public_key", "publicKey", "PublicKey", "Public Key", "public"]
    private static let remotePrivateKeyKeys = ["private_key", "privateKey", "PrivateKey", "Private Key", "private"]
    private static let remoteIdentifierKeys = ["identifier", "Identifier", "hostID", "hostId"]

    /// 把键值（Data / base64 / hex / 原始 UTF8 字符串）统一成恰好 32 字节的密钥 Data。
    static func coerceKeyData(_ value: Any) -> Data? {
        coerceKeyData(value, byteCount: 32)
    }

    private static func coerceKeyData(_ value: Any, byteCount: Int) -> Data? {
        if let data = value as? Data {
            return data.count == byteCount ? data : nil
        }
        guard let string = value as? String else { return nil }
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty == false else { return nil }
        // 64 位十六进制（32 字节）优先，避免被当成 base64 误判。
        if text.count == byteCount * 2,
           text.allSatisfy({ $0.isHexDigit }),
           let hex = hexDecoded(text),
           hex.count == byteCount {
            return hex
        }
        if let base64 = Data(base64Encoded: text), base64.count == byteCount { return base64 }
        if let utf8 = text.data(using: .utf8), utf8.count == byteCount { return utf8 }
        return nil
    }

    private static func coerceIdentifier(_ value: Any) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let data = value as? Data,
           let string = String(data: data, encoding: .utf8) {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private static func hexDecoded(_ text: String) -> Data? {
        var bytes = [UInt8]()
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard next <= text.endIndex,
                  let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    private static func firstValueRecursive(
        in dictionary: [String: Any],
        keys: [String]
    ) -> Any? {
        if let value = firstValue(in: dictionary, keys: keys) { return value }
        return firstValueRecursive(in: dictionary, keys: keys, depth: 0)
    }

    private static func firstValueRecursive(
        in dictionary: [String: Any],
        keys: [String],
        depth: Int
    ) -> Any? {
        guard depth < 3 else { return nil }
        for (_, value) in dictionary {
            guard let nested = value as? [String: Any] else { continue }
            if let found = firstValue(in: nested, keys: keys) { return found }
            if let found = firstValueRecursive(in: nested, keys: keys, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func firstValue(in dictionary: [String: Any], keys: [String]) -> Any? {
        for key in keys {
            if let value = dictionary[key] {
                if let data = value as? Data, data.isEmpty == false { return data }
                if let string = value as? String, string.isEmpty == false { return string }
            }
        }
        return nil
    }

    /// 解析配对文件数据，同时支持 plist（Lockdown）和 JSON（RemotePairing）格式。
    private static func parseDictionary(from data: Data) throws -> [String: Any] {
        // 先尝试 plist（XML / 二进制 / OpenStep）
        if let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ), let dictionary = plist as? [String: Any] {
            return dictionary
        }

        // 再尝试 JSON（iOS 17+ RemotePairing 通常为 JSON）
        if let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []),
           let dictionary = jsonObject as? [String: Any] {
            return dictionary
        }

        throw invalidFailure
    }

    private static func parseImportedDictionary(from data: Data, filename: String) throws -> [String: Any] {
        let container = try parseDictionary(from: data)
        var record = container
        var recordID: String?
        if let payload = container["PairRecordData"] {
            if let dictionary = payload as? [String: Any] {
                record = dictionary
            } else if let data = payload as? Data {
                record = try parseDictionary(from: data)
            } else if let encoded = payload as? String, let data = Data(base64Encoded: encoded) {
                record = try parseDictionary(from: data)
            } else {
                throw invalidFailure
            }
            recordID = container["PairRecordID"] as? String
        }

        // usbmuxd can store the identifier separately, in the record ID or plist filename.
        // Only restore it for Lockdown records; remote records carry their own optional binding.
        guard !containsDataOrStringRecursive(in: record, keys: remotePrivateKeyKeys) else { return record }
        let embeddedID = firstString(in: record, keys: deviceIdentifierKeys)
        let storedID = recordID.flatMap { isLegacyRecordIdentifier($0) ? $0 : nil }
        if let embeddedID, let storedID, !PairingDeviceIdentity.matches(embeddedID, storedID) {
            throw invalidFailure
        }
        let stem = (filename as NSString).deletingPathExtension
        record["UDID"] = embeddedID ?? storedID ?? (isLegacyRecordIdentifier(stem) ? stem : nil)
        return record
    }

    private static func isLegacyRecordIdentifier(_ value: String) -> Bool {
        value.range(of: #"\A(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{8}-?[0-9a-fA-F]{16})\z"#,
                    options: .regularExpression) != nil
    }

    private func loadMetadata(
        for credential: Data,
        deviceIdentifier: String?,
        fromBackup: Bool = false
    ) throws -> ValidationMetadata? {
        let source = fromBackup ? backupMetadataURL : metadataURL
        let credentialURL = fromBackup ? backupURL : fileURL
        var metadata = try JSONDecoder().decode(ValidationMetadata.self, from: Data(contentsOf: source))
        let digest = Data(SHA256.hash(data: credential))
        if let storedDigest = metadata.credentialDigest {
            return storedDigest == digest ? metadata : nil
        }

        // Older installations have no digest. A replaced credential cannot
        // inherit an older validation, even if the device identifiers match.
        let credentialDate = try credentialURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let metadataDate = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        guard let credentialDate, let metadataDate, credentialDate <= metadataDate else { return nil }
        if let deviceIdentifier, let validatedDeviceIdentifier = metadata.validatedDeviceIdentifier,
           !PairingDeviceIdentity.matches(deviceIdentifier, validatedDeviceIdentifier) { return nil }
        metadata.credentialDigest = digest
        if !fromBackup { try? writeMetadata(metadata) }
        return metadata
    }

    private func saveMetadata(_ metadata: ValidationMetadata) throws {
        var metadata = metadata
        metadata.credentialDigest = Data(SHA256.hash(data: try Data(contentsOf: fileURL)))
        try writeMetadata(metadata)
    }

    private func writeMetadata(_ metadata: ValidationMetadata) throws {
        let data = try JSONEncoder().encode(metadata)
        try data.write(to: metadataURL, options: .atomic)
        try fileProtector.protect(metadataURL)
    }

    private static let deviceIdentifierKeys = [
        "UDID", "udid", "UniqueDeviceID", "device_identifier", "DeviceIdentifier",
        "unique_device_id", "deviceId", "DeviceID", "device_id", "UniqueDeviceIdentifier"
    ]

    private static func inspect(
        _ dictionary: [String: Any]
    ) throws -> (udid: String?, isRemote: Bool) {
        let udid = firstStringRecursive(in: dictionary, keys: deviceIdentifierKeys)
        let hasRemotePrivateKey = containsDataOrStringRecursive(
            in: dictionary,
            keys: remotePrivateKeyKeys
        )
        if hasRemotePrivateKey {
            guard normalizedRemotePairingDictionary(dictionary) != nil else { throw invalidFailure }
            return (udid, true)
        }

        // Lockdown 的 UDID 只用于匹配设备，并不能完成 pair-verify。旧实现会接受
        // 仅含 UDID 的占位文件，随后在安装时才以无上下文的配对失败终止。要求完整
        // 的主机身份与证书材料，才能保证 iOS 17.0–17.3.1 的本机配对真的可用。
        guard let udid, udid.isEmpty == false,
              isCompleteLockdownPairing(dictionary) else {
            throw Self.invalidFailure
        }
        return (udid, false)
    }

    static func isCompleteLockdownPairing(_ dictionary: [String: Any]) -> Bool {
        let requiredStrings = ["UDID", "HostID", "SystemBUID"]
        let requiredData = [
            "HostCertificate", "HostPrivateKey", "RootCertificate", "RootPrivateKey"
        ]
        return requiredStrings.allSatisfy { key in
            guard let value = dictionary[key] as? String else { return false }
            return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        } && requiredData.allSatisfy { key in
            guard let value = dictionary[key] as? Data else { return false }
            return value.isEmpty == false
        }
    }

    private static func lockdownFallbackDictionary(_ raw: [String: Any]) -> [String: Any]? {
        guard isCompleteLockdownPairing(raw),
              let deviceCertificate = raw["DeviceCertificate"] as? Data, !deviceCertificate.isEmpty,
              let wifiAddress = raw["WiFiMACAddress"] as? String, !wifiAddress.isEmpty else { return nil }
        let keys: Set<String> = ["UDID", "HostID", "SystemBUID", "DeviceCertificate", "HostCertificate",
                                 "HostPrivateKey", "RootCertificate", "RootPrivateKey", "EscrowBag", "WiFiMACAddress"]
        return raw.filter { keys.contains($0.key) }
    }

    private static func firstStringRecursive(
        in dictionary: [String: Any],
        keys: [String]
    ) -> String? {
        // 先在当前层级查找
        if let value = firstString(in: dictionary, keys: keys) {
            return value
        }
        // 递归搜索嵌套字典（最多 3 层，避免无限递归）
        return firstStringRecursive(in: dictionary, keys: keys, depth: 0)
    }

    private static func firstStringRecursive(
        in dictionary: [String: Any],
        keys: [String],
        depth: Int
    ) -> String? {
        guard depth < 3 else { return nil }
        for (_, value) in dictionary {
            guard let nested = value as? [String: Any] else { continue }
            if let found = firstString(in: nested, keys: keys) {
                return found
            }
            if let found = firstStringRecursive(in: nested, keys: keys, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func containsDataOrStringRecursive(
        in dictionary: [String: Any],
        keys: [String]
    ) -> Bool {
        if containsDataOrString(in: dictionary, keys: keys) {
            return true
        }
        return containsDataOrStringRecursive(in: dictionary, keys: keys, depth: 0)
    }

    private static func containsDataOrStringRecursive(
        in dictionary: [String: Any],
        keys: [String],
        depth: Int
    ) -> Bool {
        guard depth < 3 else { return false }
        for (_, value) in dictionary {
            guard let nested = value as? [String: Any] else { continue }
            if containsDataOrString(in: nested, keys: keys) {
                return true
            }
            if containsDataOrStringRecursive(in: nested, keys: keys, depth: depth + 1) {
                return true
            }
        }
        return false
    }

    private static func firstString(
        in dictionary: [String: Any],
        keys: [String]
    ) -> String? {
        for key in keys {
            if let value = dictionary[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty == false { return trimmed }
            }
        }
        return nil
    }

    private static func containsDataOrString(
        in dictionary: [String: Any],
        keys: [String]
    ) -> Bool {
        keys.contains { key in
            if let data = dictionary[key] as? Data { return data.isEmpty == false }
            if let string = dictionary[key] as? String { return string.isEmpty == false }
            return false
        }
    }

    private static let unreadableImportFailure = ImportFailure(
        title: "无法读取配对文件",
        reason: "文件提供方没有交付可读取的文件。",
        recovery: "将文件保存到「我的 iPhone」后重新选择",
        code: "SEAL-PAIR-208a"
    )

    private static let invalidFailure = ImportFailure(
        title: "设备配对无效",
        reason: "无法读取设备配对信息（配对文件缺失、格式错误或缺少设备字段）。",
        recovery: "重新配对设备",
        code: "SEAL-PAIR-201"
    )

    private static let exportUnavailableFailure = ImportFailure(
        title: "无法导出配对文件",
        reason: "当前没有可用的设备配对文件。",
        recovery: "先导入并确认设备配对",
        code: "SEAL-PAIR-209"
    )

    private static func mismatchFailure(
        fileUDID: String,
        connectedUDID: String
    ) -> ImportFailure {
        ImportFailure(
            title: "设备配对不匹配",
            reason: "配对文件中的设备（\(fileUDID)）与当前连接的 iPhone（\(connectedUDID)）不一致。",
            recovery: "重新配对当前 iPhone",
            code: "SEAL-PAIR-206a"
        )
    }
}
