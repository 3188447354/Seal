import Foundation
import Testing
import ZIPFoundation
@testable import Seal

struct AppSourceCategoryTests {
    @Test
    func usesLabelsFromEverySourceCategoryField() throws {
        let source = try decode(#"{"name":"Test","apps":[{"name":"App","category":2}],"categories":{},"typeMap":{"2":"游戏"}}"#)
        #expect(source.apps.first?.category == "游戏")
    }

    @Test
    func neverDisplaysAnUnresolvedNumericIdentifier() throws {
        let source = try decode(#"{"name":"Test","apps":[{"name":"App","type":5}]}"#)
        #expect(source.apps.first?.category == nil)
        #expect(appSourceCategoryDisplayName("5", sourceFormat: .ningSi) == nil)
    }

    @Test
    func usesNamesPublishedInsideAppCategories() throws {
        let source = try decode(#"{"name":"Test","apps":[{"name":"App","category":{"id":3,"name":"工具"}}]}"#)
        #expect(source.apps.first?.category == "工具")
    }

    @Test
    func usesKukaCatalogLabelsOnlyForItsOwnFeed() throws {
        let kuka = try decode(#"{"name":"酷卡","sourceURL":"https://app.ioskuka.com/appstore","apps":[{"name":"App","type":"2"}]}"#)
        #expect(kuka.apps.first?.category == "游戏")
        let other = try decode(#"{"name":"Other","sourceURL":"https://example.com/appstore","apps":[{"name":"App","type":"2"}]}"#)
        #expect(other.apps.first?.category == nil)
        let explicit = try decode(#"{"sourceURL":"https://app.ioskuka.com/appstore","typeMap":{"2":"自定义"},"apps":[{"name":"App","type":"2"}]}"#)
        #expect(explicit.apps.first?.category == "自定义")
    }

    @Test
    func deviceCatalogKeepsGrantedDownloadActionsAndExplicitDenials() throws {
        let url = try #require(URL(string: "https://yuan.sjzwwe.com/appstore"))
        var source = try decode("""
        {"name":"Test","message":"【解锁码状态】已解锁。解锁码到期时间：2099-06-01 08:30:00","apps":[
          {"name":"Native","version":"1.0","lock":1,"downloadURL":"https://example.com/native.ipa"},
          {"name":"Browser","version":"1.0","lock":1,"downloadURL":"http://example.com/legacy.ipa"},
          {"name":"Action","version":"1.0","lock":1,"downloadAction":{"type":"web","url":"https://example.com/ad"}},
          {"name":"Denied","version":"1.0","lock":1,"unlocked":false,"downloadURL":"https://example.com/denied.ipa"},
          {"name":"Empty","version":"1.0","lock":1,"downloadURL":""}
        ]}
        """)
        let membership = try #require(source.deviceMembershipTerm)
        #expect(AppSourcePublishedAccess.membershipIsActive(membership))
        source.applyGrantedDownloads(relativeTo: url, knownDeviceCatalog: true)
        #expect(source.apps.filter(\.hasSourceDownloadAccess).map(\.name) == ["Native", "Browser", "Action"])
        #expect(source.apps.filter(\.isLocked).map(\.name) == ["Denied", "Empty"])
    }

    @Test
    func anonymousCatalogCannotGrantPaidDownloads() throws {
        let url = try #require(URL(string: "https://yuan.sjzwwe.com/appstore"))
        var source = try decode("""
        {"name":"Test","message":"【解锁码状态】已到期或未解锁。","apps":[
          {"name":"Native","version":"1.0","lock":1,"downloadURL":"https://example.com/native.ipa"}
        ]}
        """)
        source.applyGrantedDownloads(relativeTo: url, knownDeviceCatalog: true)
        let allLocked = source.apps.allSatisfy(\.isLocked)
        #expect(allLocked)
    }

    @Test
    func lockedSheetMatchesTheSameReleaseWhenTheSourcePublishesItsLink() throws {
        let cached = try decode(#"{"apps":[{"name":"Same","version":"2","lock":1}]}"#)
        let current = try decode("""
        {"apps":[
          {"name":"Same","version":"1","downloadURL":"https://example.com/1.ipa"},
          {"name":"Same","version":"2","downloadURL":"https://example.com/2.ipa"}
        ]}
        """)
        let previous = try #require(cached.apps.first)
        #expect(previous.matchingSourceEntry(in: current.apps)?.selectedVersion?.version == "2")
    }

    @Test
    func separateUnlockStatusAndExpiryUseThePublishedExpiry() throws {
        let term = try #require(AppSourcePublishedAccess.membershipTerm(
            in: "【解锁码状态】已解锁。<br>解锁码到期时间：2099年6月1日 08:30:00"
        ))
        #expect(AppSourcePublishedAccess.cardMembershipText(term) == "2099年6月1日 08:30:00")
        #expect(AppSourcePublishedAccess.membershipIsActive(term))
        let expired = try #require(AppSourcePublishedAccess.membershipTerm(
            in: "【解锁码状态】已解锁。\n解锁码到期时间：2021-06-01 08:30:00"
        ))
        #expect(!AppSourcePublishedAccess.membershipIsActive(expired))
        #expect(AppSourcePublishedAccess.cardMembershipText("已解锁。") == "已解锁")
    }

    @Test
    func deviceOnlyPackageLinksMustMatchWithheldPublicReleases() throws {
        let url = try #require(URL(string: "https://yuan.sjzwwe.com/appstore"))
        let publicCatalog = try decode("""
        {"apps":[
          {"name":"Granted","version":"1","lock":1},
          {"name":"Browser","version":"1","lock":1},
          {"name":"Payment","version":"1","lock":1},
          {"name":"Denied","version":"1","lock":1},
          {"name":"PublicURL","version":"1","lock":1,"downloadURL":"https://example.com/old.ipa"}
        ]}
        """)
        var deviceCatalog = try decode("""
        {"payURL":"https://example.com/pay","apps":[
          {"name":"Granted","version":"1","lock":1,"downloadURL":"https://example.com/granted.ipa"},
          {"name":"Browser","version":"1","lock":1,"downloadURL":"http://example.com/granted.ipa"},
          {"name":"Payment","version":"1","lock":1,"isLanZouCloud":true,"downloadURL":"https://example.com/pay?item=1"},
          {"name":"Denied","version":"1","lock":1,"unlocked":false,"downloadURL":"https://example.com/denied.ipa"},
          {"name":"PublicURL","version":"1","lock":1,"downloadURL":"https://example.com/new.ipa"}
        ]}
        """)
        let grantedCount = deviceCatalog.applyDeviceOnlyLinks(relativeTo: url, publicCatalog: publicCatalog)
        #expect(grantedCount == 2)
        #expect(deviceCatalog.deviceCatalogGrantCount == 2)
        #expect(deviceCatalog.apps.filter(\.hasSourceDownloadAccess).map(\.name) == ["Granted", "Browser"])
        deviceCatalog.subtitle = "【解锁码状态】已到期。"
        let expiredCount = deviceCatalog.applyDeviceOnlyLinks(relativeTo: url, publicCatalog: publicCatalog)
        #expect(expiredCount == 0)
    }

    @Test
    func advertisedPlaceholderIsNotEvidenceOfDeviceAccess() throws {
        let source = try #require(URL(string: "https://catalog.example/appstore"))
        var catalog = try decode("""
        {"apps":[{"name":"Example","version":"1","lock":1,
        "downloadURL":"https://app.iosqm.top/decoy/example.ipa"}]}
        """)
        catalog.applyGrantedDownloads(relativeTo: source, knownDeviceCatalog: true)
        #expect(catalog.apps.first?.isLocked == true)
    }

    @Test
    func directFilesUseTheDownloadQueueAndExplicitWebActionsKeepTheirDestination() throws {
        let qianxue = try #require(URL(string: "https://yuan.sjzwwe.com/appstore"))
        let other = try #require(URL(string: "https://example.com/appstore"))
        let catalog = try decode("""
        {"apps":[
          {"name":"Legacy","version":"1","downloadURL":"http://103.236.52.42:5244/files/legacy.ipa"},
          {"name":"Marked","version":"1","isLanZouCloud":true,"downloadURL":"/files/marked.ipa?token=test"},
          {"name":"Browser","version":"1","downloadAction":{"type":"web","url":"https://example.com/ad.ipa"}},
          {"name":"Direct","version":"1","getAction":{"type":"download","url":"https://example.com/file?id=1"}},
          {"name":"PublishedFile","version":"1","isLanZouCloud":true,"downloadURL":"/placeholder.ipa","fileURL":"/files?id=1"}
        ]}
        """)
        let legacy = try #require(catalog.apps[0].selectedVersion)
        #expect(legacy.externalAction(relativeTo: qianxue) == nil)
        #expect(legacy.packageURL(relativeTo: qianxue)?.scheme == "http")
        #expect(legacy.packageURL(relativeTo: other)?.scheme == "https")
        let wrongPort = try #require(URL(string: "http://103.236.52.42/files/legacy.ipa"))
        #expect(!AppSourcePackageTransport.allows(wrongPort, legacySource: true))

        let marked = try #require(catalog.apps[1].selectedVersion)
        #expect(marked.externalAction(relativeTo: other) == nil)
        #expect(marked.packageURL(relativeTo: other)?.query == "token=test")

        let web = try #require(catalog.apps[2].selectedVersion)
        let restored = try JSONDecoder().decode(AppSourceVersion.self, from: JSONEncoder().encode(web))
        #expect(restored.externalAction(relativeTo: other)?.url.path == "/ad.ipa")
        #expect(restored.packageURL(relativeTo: other) == nil)
        #expect(catalog.apps[3].selectedVersion?.packageURL(relativeTo: other)?.path == "/file")
        #expect(catalog.apps[4].selectedVersion?.externalAction(relativeTo: other) == nil)
        #expect(catalog.apps[4].selectedVersion?.packageURL(relativeTo: other)?.path == "/files")
    }

    @Test
    func recognizesDeviceEchoAndExpiryInUnstructuredAnnouncements() throws {
        let catalog = try decode(#"{"apps":[],"message":"当前设备UDID：00008111-000000000000001E\n当前设备到期时间：2099-06-01 08:30:00"}"#)
        #expect(catalog.confirmsDevice("00008111-000000000000001e"))
        #expect(!catalog.explicitlyAnonymousDevice)
        #expect(AppSourcePublishedAccess.cardMembershipText(catalog.deviceMembershipTerm) == "2099-06-01 08:30:00")

        let anonymous = try decode(#"{"apps":[],"message":"当前设备UDID:未提供UDID\n当前设备到期时间超过有效期或未解锁源"}"#)
        #expect(anonymous.explicitlyAnonymousDevice)
        #expect(!anonymous.confirmsDevice("00008111-000000000000001E"))
        #expect(AppSourcePublishedAccess.cardMembershipText(anonymous.deviceMembershipTerm) == "未解锁")
    }

    @Test
    func grantedArchiveStillUsesDeviceDownloadAfterCaching() throws {
        let source = try #require(URL(string: "https://example.com/appstore"))
        var catalog = try decode("""
        {"message":"会员到期时间：2099-06-01","apps":[
          {"name":"Paid","lock":1,"version":"1","downloadURL":"https://example.com/v1.ipa"},
          {"name":"Free","lock":0,"version":"1","downloadURL":"https://example.com/free.ipa"}
        ]}
        """)
        catalog.applyGrantedDownloads(relativeTo: source, knownDeviceCatalog: true)
        let paid = catalog.apps[0]
        #expect(!paid.isLocked)
        #expect(paid.requiresDeviceDownload)
        let cached = try JSONDecoder().decode(AppSourceApp.self, from: JSONEncoder().encode(paid.metadataWithoutDownloadLinks))
        #expect(!cached.isLocked)
        #expect(cached.requiresDeviceDownload)
        #expect(cached.selectedVersion?.downloadURLString == nil)
        #expect(!catalog.apps[1].requiresDeviceDownload)
    }

    @Test
    func validatesDownloadedArchiveBeforeOfferingImport() throws {
        let archive = try Archive(accessMode: .create, pathEncoding: nil)
        let plainFile = Data("text".utf8)
        try archive.addEntry(with: "Readme.txt", type: .file, uncompressedSize: Int64(plainFile.count)) {
            index, length in plainFile.subdata(in: Int(index)..<(Int(index) + length))
        }
        let containsOnlyText = try IPAArchivePathPolicy.canImportDownloadedIPA(in: archive)
        #expect(!containsOnlyText)

        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.source", "CFBundleExecutable": "Demo"],
            format: .binary, options: 0
        )
        try archive.addEntry(with: "Payload/Demo.app/Info.plist", type: .file, uncompressedSize: Int64(info.count)) {
            index, length in info.subdata(in: Int(index)..<(Int(index) + length))
        }
        let missingExecutable = try IPAArchivePathPolicy.canImportDownloadedIPA(in: archive)
        #expect(!missingExecutable)
        try archive.addEntry(with: "Payload/Demo.app/Demo", type: .file, uncompressedSize: Int64(plainFile.count)) {
            index, length in plainFile.subdata(in: Int(index)..<(Int(index) + length))
        }
        let canImport = try IPAArchivePathPolicy.canImportDownloadedIPA(in: archive)
        #expect(canImport)
    }

    @Test
    func classifiesSourceResponseByContentBeforeChecksum() {
        let placeholder = Data("Protected package placeholder. This file is not an installable IPA.".utf8)
        #expect(AppSourcePackageTransport.classifyFileResponse(placeholder, mimeType: "application/octet-stream") == .placeholder)
        #expect(AppSourcePackageTransport.classifyFileResponse(Data([0x50, 0x4B, 0x03, 0x04]), mimeType: "text/html") == .archive)
        #expect(AppSourcePackageTransport.classifyFileResponse(Data("<!DOCTYPE html>".utf8), mimeType: nil) == .page)
        #expect(AppSourcePackageTransport.classifyFileResponse(Data([0xFE, 0xED, 0xFA, 0xCF]), mimeType: nil) == .other)
    }

    @Test
    func iOSQMVerifiedMemberCanRequestRealLinkWithoutTreatingPlaceholderAsAuthorized() throws {
        let url = "https://app.iosqm.top/appstore"
        let catalog = try decode(#"""
        {"name":"Test","apps":[{"name":"Demo","lock":"1","version":"1.0","downloadURL":"/decoy/sample.ipa"}]}
        """#)
        let app = try #require(catalog.apps.first)
        let version = try #require(app.selectedVersion)
        var source = AppSourceSubscription(id: UUID(), sourceURL: url, name: "Test", apps: [app], updatedAt: .now)
        source.publishedMembershipTerm = "已解锁"
        #expect(!source.shouldResolveMemberDownload(for: app))
        source.deviceLookupUsesQuery = true
        #expect(source.shouldResolveMemberDownload(for: app))
        #expect(throws: AppSourceSubscription.DownloadResolutionError.authorizationRequired) {
            try source.resolveDownload(for: app, version: version)
        }
        source.publishedMembershipTerm = "已过期"
        #expect(!source.shouldResolveMemberDownload(for: app))
        source.publishedMembershipTerm = "已解锁"
        let denied = try decode(#"""
        {"name":"Test","apps":[{"name":"Demo","isUnlocked":false,"version":"1.0","downloadURL":"/decoy/sample.ipa"}]}
        """#)
        #expect(!source.shouldResolveMemberDownload(for: try #require(denied.apps.first)))
    }

    @Test
    func membershipLookupWorksForAnotherSourceWithoutGrantingDownloadItself() throws {
        let catalog = try decode(#"{"name":"Test","apps":[{"name":"Demo","lock":"1","version":"1.0","downloadURL":"https://files.example/app.ipa"}]}"#)
        let app = try #require(catalog.apps.first)
        let version = try #require(app.selectedVersion)
        var source = AppSourceSubscription(id: UUID(), sourceURL: "https://provider.example/appstore",
                                           name: "Test", apps: [app], updatedAt: .now)
        source.deviceLookupUsesQuery = false
        source.publishedMembershipTerm = "已解锁"
        #expect(source.shouldResolveMemberDownload(for: app))
        #expect(throws: AppSourceSubscription.DownloadResolutionError.authorizationRequired) {
            try source.resolveDownload(for: app, version: version)
        }
    }

    @Test
    func savedMembershipAndPackageExpiryAreIndependent() throws {
        let catalog = try decode(#"{"name":"Test","apps":[{"name":"Demo","lock":"0","requiresDeviceDownload":true,"version":"1.0","downloadURL":"https://files.example/app.ipa?expires=2000"}]}"#)
        let app = try #require(catalog.apps.first)
        let version = try #require(app.selectedVersion)
        let source = AppSourceSubscription(id: UUID(), sourceURL: "https://provider.example/appstore",
            name: "Test", apps: [app], updatedAt: .now, publishedMembershipTerm: "永久有效",
            catalogDeviceKey: "fixture-device")
        let restored = try JSONDecoder().decode(AppSourceSubscription.self, from: JSONEncoder().encode(source))
        let before = Date(timeIntervalSince1970: 1000)
        let after = Date(timeIntervalSince1970: 3000)
        #expect(restored.reusableDownload(for: app, version: version, deviceKey: "fixture-device",
                                          allowsExternalActions: true, now: before) != nil)
        #expect(restored.reusableDownload(for: app, version: version, deviceKey: "other-device",
                                          allowsExternalActions: true, now: before) == nil)
        #expect(restored.reusableDownload(for: app, version: version, deviceKey: "fixture-device",
                                          allowsExternalActions: true, now: after) == nil)
        #expect(restored.deviceAuthorizationStatus == "已解锁")
        let publicApp = app.publicOfficialMetadata(relativeTo: try #require(source.url))
        #expect(publicApp.isLocked)
        #expect(publicApp.selectedVersion?.downloadURL == nil)
    }

    @Test
    func liveContainerOnlyReusesTheReadyIPAForTheSelectedRelease() throws {
        let catalog = try decode(#"{"name":"Test","apps":[{"name":"Demo","versions":[{"version":"2.0","downloadURL":"https://files.example/current.ipa","sha256":"aa"},{"version":"1.0","downloadURL":"https://files.example/old.ipa"}]}]}"#)
        let app = try #require(catalog.apps.first)
        let source = AppSourceSubscription(id: UUID(), sourceURL: "https://provider.example/appstore",
                                           name: "Test", apps: [app], updatedAt: .now)
        let file = URL(fileURLWithPath: "/tmp/fixture.ipa")
        let version = try #require(app.versions.first)
        let rotated = AppSourceVersion(version: version.version, buildVersion: version.buildVersion, date: version.date,
            downloadURLString: "https://files.example/current.ipa?ticket=else", size: version.size,
            minOSVersion: version.minOSVersion, maxOSVersion: version.maxOSVersion, sha256: version.sha256)
        var row = AppSourceDownloadStatus(id: AppSourceDownloadStatus.key(app: app, source: source),
            app: app, source: source, version: version, downloadURL: try #require(version.downloadURL),
            phase: .ready, progress: nil, localURL: file, message: nil)
        #expect(row.localIPA(for: rotated) == file)
        #expect(row.localIPA(for: app.versions[1]) == nil)
        row.pluginKind = .deb
        #expect(row.localIPA(for: version) == nil)
        row.pluginKind = nil
        row.phase = .downloading
        #expect(row.localIPA(for: version) == nil)
    }

    @Test
    func sourceListCacheIsInvalidatedByAtomicCatalogReplacement() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalogURL = directory.appending(path: "AppSources.json")
        let listURL = directory.appending(path: "AppSourceList.json")
        let source = AppSourceSubscription(id: UUID(), sourceURL: "https://provider.example/appstore",
                                          name: "Added", apps: [], updatedAt: .now)
        let encoder = JSONEncoder()
        let data = try encoder.encode([source])
        try data.write(to: catalogURL, options: .atomic)
        let revision = try #require(AppSourceListCache.Revision(catalogURL: catalogURL))
        let entries = [AppSourceListEntry(source)]
        try encoder.encode(AppSourceListCache(revision: revision, entries: entries)).write(to: listURL, options: .atomic)
        #expect(AppSourceListCache.read(at: listURL, catalogURL: catalogURL) == entries)
        try data.write(to: catalogURL, options: .atomic)
        #expect(AppSourceListCache.read(at: listURL, catalogURL: catalogURL) == nil)
    }

    @MainActor
    @Test
    func savedSourceListAndOfficialAuthorizationRestoreIndependently() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let catalog = try decode(#"{"name":"Test","apps":[{"name":"Demo","lock":"0","requiresDeviceDownload":true,"version":"1.0","downloadURL":"https://files.example/app.ipa"}]}"#)
        let added = AppSourceSubscription(id: UUID(), sourceURL: "https://provider.example/appstore",
                                          name: "Added", apps: catalog.apps, updatedAt: .now)
        let official = AppSourceSubscription(id: SealOfficialSourceEndpoint.sourceID,
            sourceURL: SealOfficialSourceEndpoint.catalogURL.absoluteString,
            name: "Official", apps: catalog.apps, updatedAt: .now, publishedMembershipTerm: "永久有效")
        let encoder = JSONEncoder()
        try encoder.encode([added]).write(to: directory.appending(path: "AppSources.json"))
        try encoder.encode(official).write(to: directory.appending(path: "OfficialSourceCatalog.json"))
        let now = Date().timeIntervalSinceReferenceDate
        let payload: [String: Any] = [
            "deviceIdentifier": "fixture-device", "savedAt": now, "locks": [false],
            "source": try JSONSerialization.jsonObject(with: encoder.encode(official))
        ]
        try JSONSerialization.data(withJSONObject: payload)
            .write(to: directory.appending(path: "OfficialSourceCatalog-Authorized.json"))

        let model = AppSourcesViewModel(cacheDirectory: directory)
        await model.loadLocalCache()
        #expect(model.sources == [added])
        #expect(model.officialSource == nil)

        await model.restoreOfficialCatalogCache(deviceIdentifier: "other-device")
        #expect(model.officialSource?.apps.first?.isLocked == true)
        #expect(model.officialSource?.apps.first?.selectedVersion?.downloadURL == nil)
        let publicGeneration = model.officialCatalogGeneration

        await model.restoreOfficialCatalogCache(deviceIdentifier: "fixture-device")
        #expect(model.officialSource?.deviceAuthorizationStatus == "已解锁")
        #expect(model.officialSource?.apps.first?.selectedVersion?.downloadURL != nil)
        #expect(model.officialCatalogGeneration > publicGeneration)
        #expect(model.sources == [added])
    }

    @Test
    func projectsGitHubReleaseAssetsIntoStableApplicationVersions() throws {
        let repository = try #require(GitHubReleaseAppSource(url: URL(string: "https://github.com/Owner/Demo/releases")!))
        #expect(repository.catalogURL.absoluteString == "https://github.com/owner/demo/releases")
        let data = Data(#"""
        [
          {"tag_name":"v1.0","draft":false,"published_at":"2026-01-01T00:00:00Z","body":"First",
           "assets":[{"name":"Demo_v1.0.ipa","size":12,"state":"uploaded",
                      "browser_download_url":"https://github.com/Owner/Demo/releases/download/v1.0/Demo_v1.0.ipa"}]},
          {"tag_name":"v1.1","draft":false,"published_at":"2026-02-01T00:00:00Z","body":"Update",
           "assets":[{"name":"Demo_v1.1.ipa","size":24,"state":"uploaded",
                      "browser_download_url":"https://github.com/Owner/Demo/releases/download/v1.1/Demo_v1.1.ipa"},
                     {"name":"Notes.pdf","size":4,"state":"uploaded",
                      "browser_download_url":"https://github.com/Owner/Demo/releases/download/v1.1/Notes.pdf"}]}
        ]
        """#.utf8)
        let catalog = try repository.catalog(from: data)
        #expect(catalog.apps.count == 1)
        let app = try #require(catalog.apps.first)
        #expect(app.name == "Demo")
        #expect(app.versions.compactMap(\.version) == ["1.1", "1.0"])
        #expect(app.versions.first?.size == 24)
        #expect(app.versions.first?.localizedDescription == "Update")
        #expect(GitHubReleaseAppSource(url: URL(string: "https://github.com/Owner/Demo/raw/main/feed.json")!) == nil)
    }

    @Test
    func privateGitHubAssetsKeepAuthorizationOnTheAPIOriginOnly() throws {
        let repository = try #require(GitHubReleaseAppSource(url: URL(string: "https://github.com/Owner/Demo")!))
        let releases = Data(#"""
        [{"tag_name":"v1.0","draft":false,"assets":[{"id":42,"name":"Demo.ipa","size":10,"state":"uploaded",
          "browser_download_url":"https://github.com/Owner/Demo/releases/download/v1.0/Demo.ipa"}]}]
        """#.utf8)
        let privateCatalog = try repository.catalog(from: releases, authenticated: true)
        let privateAsset = try #require(privateCatalog.apps.first?.selectedVersion?.downloadURL)
        #expect(repository.ownsAssetURL(privateAsset))
        #expect(!repository.ownsAssetURL(URL(string: "https://api.github.com/repos/Owner/Other/releases/assets/42")!))
        let publicCatalog = try repository.catalog(from: releases)
        #expect(publicCatalog.apps.first?.selectedVersion?.downloadURL?.host == "github.com")
        #expect(try GitHubReleaseAppSource.repositoryIsPrivate(Data(#"{"private":true}"#.utf8)))

        var request = URLRequest(url: privateAsset)
        request.setValue("Bearer test-token", forHTTPHeaderField: "Authorization")
        #expect(GitHubReleaseAppSource.redirectedAssetRequest(request)?.value(forHTTPHeaderField: "Authorization") != nil)
        request.url = URL(string: "https://release-assets.githubusercontent.com/path")
        #expect(GitHubReleaseAppSource.redirectedAssetRequest(request)?.url == request.url)
        #expect(GitHubReleaseAppSource.redirectedAssetRequest(request)?.value(forHTTPHeaderField: "Authorization") == nil)
        request.url = URL(string: "https://release-assets.githubusercontent.com.example/path")
        #expect(GitHubReleaseAppSource.redirectedAssetRequest(request) == nil)
        request.url = URL(string: "http://api.github.com/repos/Owner/Demo/releases/assets/42")
        #expect(GitHubReleaseAppSource.redirectedAssetRequest(request) == nil)
    }

    @Test
    func sourceSearchFindsCommonPolyphonicNamesByPinyin() throws {
        let catalog = try decode(#"{"name":"Test","apps":[{"name":"地图"},{"name":"网易云音乐"}]}"#)
        let index = try #require(AppSourceSearchIndex(apps: catalog.apps, format: catalog.sourceFormat, revision: "test"))
        #expect(index.matches("ditu").map(\.name) == ["地图"])
        #expect(index.matches("wangyiyunyinyue").map(\.name) == ["网易云音乐"])
    }

    @Test
    func selectsSameReleaseFileOverIOSQMPlaceholder() throws {
        let base = "https://app.iosqm.top/appstore"
        let publicCatalog = try decode(#"""
        {"name":"Test","apps":[{"name":"Demo","versions":[
          {"version":"1.0","downloadURL":"http://app.iosqm.top/decoy/sample.ipa"}
        ]}]}
        """#)
        let app = try #require(publicCatalog.apps.first)
        let version = try #require(app.selectedVersion)
        var subscription = AppSourceSubscription(id: UUID(), sourceURL: base, name: "Test",
                                                 apps: publicCatalog.apps, updatedAt: .now)
        #expect(throws: AppSourceSubscription.DownloadResolutionError.placeholderAddress) {
            try subscription.resolveDownload(for: app, version: version)
        }

        let deviceCatalog = try decode(#"""
        {"name":"Test","apps":[{"name":"Demo","versions":[
          {"version":"1.0","downloadURL":"/decoy/sample.ipa"},
          {"version":"2.0","downloadURL":"/files/other.ipa"},
          {"version":"1.0","downloadURL":"/files/authorized.ipa"}
        ]}]}
        """#)
        subscription.apps = deviceCatalog.apps
        let resolved = try subscription.resolveDownload(for: app, version: version)
        #expect(resolved.url.path == "/files/authorized.ipa")
        #expect(resolved.version.version == "1.0")

        #expect(throws: AppSourceSubscription.DownloadResolutionError.placeholderAddress) {
            try subscription.resolveDownload(for: app, version: version, excluding: resolved.url)
        }
    }

    @Test
    func resolvesAuthorizedActionsAfterRefreshingTheSelectedVersion() throws {
        let catalogURL = "https://example.com/appstore"
        let locked = try decode(#"""
        {"name":"Source","apps":[{"name":"Demo","bundleIdentifier":"com.example.demo","lock":"1","version":"1.0"}]}
        """#)
        let app = try #require(locked.apps.first)
        let selected = try #require(app.selectedVersion)
        var authorized = try decode(#"""
        {"name":"Source","apps":[{"name":"Demo","bundleIdentifier":"com.example.demo","lock":"1","versions":[
          {"version":"2.0","downloadURL":"/newer.ipa"},
          {"version":"1.0","downloadAction":{"type":"web","url":"/verified-download"}}
        ]}]}
        """#)
        authorized.publishedMembershipTerm = "已解锁"
        authorized.applyGrantedDownloads(relativeTo: try #require(URL(string: catalogURL)), knownDeviceCatalog: true)
        var source = AppSourceSubscription(id: UUID(), sourceURL: catalogURL, name: "Source",
                                          apps: authorized.apps, updatedAt: .now)
        let resolved = try source.resolveAcquisition(for: app, version: selected)
        let downloadPage = try #require(URL(string: "https://example.com/verified-download"))
        #expect(resolved.version.version == "1.0")
        #expect(resolved.action == .website(downloadPage))
        #expect(throws: AppSourceSubscription.DownloadResolutionError.versionUnavailable) {
            try source.resolveDownload(for: app, version: selected)
        }

        let denied = try decode(#"""
        {"name":"Source","apps":[{"name":"Demo","bundleIdentifier":"com.example.demo","isUnlocked":false,"version":"1.0",
        "downloadAction":{"type":"web","url":"/verified-download"}}]}
        """#)
        source.apps = denied.apps
        #expect(throws: AppSourceSubscription.DownloadResolutionError.authorizationRequired) {
            try source.resolveAcquisition(for: app, version: selected)
        }
    }

    @Test
    func selectsRefreshedDateForSameDownloadBuild() throws {
        let publicCatalog = try decode(#"""
        {"name":"Test","apps":[{"name":"Demo","versions":[
          {"version":"1.0","buildVersion":"42","date":"2026-12-01","downloadURL":"/decoy/demo.ipa"}
        ]}]}
        """#)
        let deviceCatalog = try decode(#"""
        {"name":"Test","apps":[{"name":"Demo","versions":[
          {"version":"1.0","buildVersion":"43","date":"2026-12-03","downloadURL":"/files/other.ipa"},
          {"version":"1.0","buildVersion":"42","date":"2026-12-03","downloadURL":"/files/authorized.ipa"}
        ]}]}
        """#)
        let app = try #require(publicCatalog.apps.first)
        let version = try #require(app.selectedVersion)
        let subscription = AppSourceSubscription(id: UUID(), sourceURL: "https://app.iosqm.top/appstore",
                                                 name: "Test", apps: deviceCatalog.apps, updatedAt: .now)
        let match = try subscription.resolveDownload(for: app, version: version)
        #expect(match.url.path == "/files/authorized.ipa")
        #expect(throws: AppSourceSubscription.DownloadResolutionError.placeholderAddress) {
            try subscription.resolveDownload(for: app, version: version, excluding: match.url)
        }
    }

    @Test
    func refreshesExpiredDownloadWithoutSelectingAnotherVersion() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SourceDownloadFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let base = try #require(URL(string: "https://source-download.example/appstore"))
        let oldCatalogURL = base.appending(queryItems: [.init(name: "ticket", value: "old")])
        let currentCatalogURL = base.appending(queryItems: [.init(name: "ticket", value: "new")])
        let (oldData, _) = try await session.data(from: oldCatalogURL)
        let oldCatalog = try JSONDecoder().decode(AppSourceCatalogDocument.self, from: oldData)
        let app = try #require(oldCatalog.apps.first)
        let version = try #require(app.selectedVersion)
        let staleURL = try #require(version.packageURL(relativeTo: base))
        let (_, staleResponse) = try await session.data(from: staleURL)
        #expect((staleResponse as? HTTPURLResponse)?.statusCode == 403)

        let (currentData, _) = try await session.data(from: currentCatalogURL)
        let currentCatalog = try JSONDecoder().decode(AppSourceCatalogDocument.self, from: currentData)
        let subscription = AppSourceSubscription(id: UUID(), sourceURL: base.absoluteString,
                                                 name: "Test", apps: currentCatalog.apps, updatedAt: .now)
        let resolved = try subscription.resolveDownload(for: app, version: version)
        #expect(resolved.version.version == "1.0")
        #expect(resolved.url.path == "/current.ipa")

        let (package, response) = try await session.data(from: resolved.url)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(!AppSourcePackageTransport.isProtectedPlaceholder(package))
        let archive = try Archive(data: package, accessMode: .read, pathEncoding: nil)
        let importable = try IPAArchivePathPolicy.canImportDownloadedIPA(in: archive)
        #expect(importable)
    }

    private func decode(_ json: String) throws -> AppSourceCatalogDocument {
        try JSONDecoder().decode(AppSourceCatalogDocument.self, from: Data(json.utf8))
    }
}


private final class SourceDownloadFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "source-download.example" }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        do {
            let reply = try Self.response(for: url)
            guard let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": reply.type]) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func response(for url: URL) throws -> (status: Int, type: String, data: Data) {
        switch url.path {
        case "/appstore":
            let old = url.query == "ticket=old"
            let releases = old
                ? #"[{"version":"1.0","downloadURL":"/expired.ipa"}]"#
                : #"[{"version":"2.0","downloadURL":"/other.ipa"},{"version":"1.0","downloadURL":"/current.ipa"}]"#
            let json = #"{"apps":[{"name":"Test App","bundleIdentifier":"com.example.test","versions":"# + releases + "}]}"
            return (200, "application/json", Data(json.utf8))
        case "/expired.ipa":
            return (403, "text/plain", Data("Expired download".utf8))
        case "/current.ipa":
            let archive = try Archive(accessMode: .create, pathEncoding: nil)
            let info = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": "com.example.test", "CFBundleExecutable": "Demo"],
                format: .binary, options: 0
            )
            for (path, data) in [
                ("Payload/Demo.app/Info.plist", info),
                ("Payload/Demo.app/Demo", Data([0xCF, 0xFA, 0xED, 0xFE]))
            ] {
                try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) {
                    index, length in data.subdata(in: Int(index)..<(Int(index) + length))
                }
            }
            guard let data = archive.data else { throw URLError(.cannotDecodeContentData) }
            return (200, "application/octet-stream", data)
        default:
            return (404, "text/plain", Data())
        }
    }
}
