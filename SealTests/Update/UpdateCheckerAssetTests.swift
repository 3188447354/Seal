import CryptoKit
import Foundation
import Testing
@testable import Seal

/// 应用内更新是一条远程代码投递通道：装进设备的 IPA 完全由 Release 响应决定。
/// `browser_download_url` 是不可信输入 —— 不校验来源就等于允许从任意域名拉 IPA。
struct UpdateCheckerAssetTests {

    @Test
    func downloadProgressIsDeterminateWhenTheResponseHasAContentLength() {
        #expect(UpdateDownloadProgress.fraction(received: 25, total: 100) == 0.25)
        #expect(UpdateDownloadProgress.fraction(received: 150, total: 100) == 1)
    }

    @Test
    func downloadProgressRemainsIndeterminateWhenTheTotalIsUnknown() {
        #expect(UpdateDownloadProgress.fraction(received: 25, total: nil) == nil)
        #expect(UpdateDownloadProgress.fraction(received: 25, total: 0) == nil)
    }

    @Test
    func releaseVersionHeadingIsNotRepeatedInUpdateItems() {
        let items = UpdateNoticeContentPolicy.changeItems(
            from: "# v0.1.36\n- 修复续签\n\n### 界面\n- 调整更新抽屉",
            version: "0.1.36"
        )

        #expect(items == ["修复续签", "界面", "调整更新抽屉"])
    }

    @Test
    func updateNotesKeepHeadingsListsAndInlineFormatting() {
        #expect(UpdateNoticeContentPolicy.blocks(
            from: "# Seal 1.1.0\n## 更新内容\n### 新增功能\n- 支持 **下载**\n1. 适配小屏\n普通正文",
            version: "1.1.0"
        ) == [
            .heading("新增功能"), .item("•", "支持 **下载**"),
            .item("1.", "适配小屏"), .paragraph("普通正文")
        ])
    }

    @Test
    func remotePolicyRequiresAnUnexpiredAuthenticSignature() throws {
        let key = Curve25519.Signing.PrivateKey()
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = ISO8601DateFormatter()
        let fields: [String: Any] = [
            "schemaVersion": 1, "revision": 2,
            "issuedAt": formatter.string(from: timestamp.addingTimeInterval(-60)),
            "expiresAt": formatter.string(from: timestamp.addingTimeInterval(60)),
            "latestVersion": "1.1.0", "minimumSupportedVersion": "1.0.3",
            "downloadURL": "https://seal.749863.xyz", "releaseNotes": "## 新增功能"
        ]
        let payload = try JSONSerialization.data(withJSONObject: fields)
        let signature = try key.signature(for: payload)
        let envelope = try JSONSerialization.data(withJSONObject: [
            "payload": payload.base64EncodedString(), "signature": signature.base64EncodedString()
        ])
        let publicKey = key.publicKey.rawRepresentation
        let accepted = try #require(UpdateRemotePolicy.verify(envelope, now: timestamp, publicKey: publicKey))
        #expect(accepted.policy.minimumSupportedVersion == "1.0.3")
        #expect(accepted.policy.downloadURL == UpdateRemotePolicy.defaultDownloadURL)
        #expect(UpdateRemotePolicy.verify(envelope, now: timestamp.addingTimeInterval(60), publicKey: publicKey) == nil)

        let tamperedPayload = try JSONSerialization.data(withJSONObject: fields.merging(
            ["minimumSupportedVersion": "1.1.0"], uniquingKeysWith: { _, updated in updated }
        ))
        let tampered = try JSONSerialization.data(withJSONObject: [
            "payload": tamperedPayload.base64EncodedString(), "signature": signature.base64EncodedString()
        ])
        #expect(UpdateRemotePolicy.verify(tampered, now: timestamp, publicKey: publicKey) == nil)
        #expect(UpdateRemotePolicy.verify(envelope, now: timestamp, publicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation) == nil)
    }

    @Test
    func manualCheckRefreshesSuccessfulLatestResult() async {
        let cache = UpdateCheckCache()
        let counter = UpdateCheckLoadCounter()

        let first = await cache.result(force: false) {
            await counter.increment()
            return .latest
        }
        let second = await cache.result(force: true) {
            await counter.increment()
            return .available(UpdateNotice(
                version: "0.1.64",
                title: "Seal 0.1.64",
                message: "",
                downloadURL: nil,
                ipaDownloadURL: nil,
                sha256DownloadURL: nil,
                ipaDownloadSize: nil
            ))
        }

        if case .latest = first {} else { Issue.record("Expected first result to be latest") }
        if case .available(let notice) = second {
            #expect(notice.version == "0.1.64")
        } else {
            Issue.record("Manual check should load the new release")
        }
        #expect(await counter.value == 2)
    }

    @Test
    func automaticCheckReusesSuccessfulResult() async {
        let cache = UpdateCheckCache()
        let counter = UpdateCheckLoadCounter()

        _ = await cache.result(force: false) {
            await counter.increment()
            return .latest
        }
        _ = await cache.result(force: false) {
            await counter.increment()
            return .unavailable(.network)
        }

        #expect(await counter.value == 1)
    }

    @Test
    func manualCheckRetriesAnUnavailableResult() async {
        let cache = UpdateCheckCache()
        let counter = UpdateCheckLoadCounter()

        let first = await cache.result(force: false) {
            await counter.increment()
            return .unavailable(.network)
        }
        let second = await cache.result(force: true) {
            await counter.increment()
            return .latest
        }

        if case .unavailable(.network) = first {} else { Issue.record("Expected the first request to fail") }
        if case .latest = second {} else { Issue.record("Manual retry should accept the recovered result") }
        #expect(await counter.value == 2)
    }

    @Test
    func acceptsGitHubDownloadHostsOverHTTPS() throws {
        for raw in [
            "https://github.com/sun/Seal-Releases/releases/download/1.0/Seal.ipa",
            "https://objects.githubusercontent.com/github-production-release-asset/x/y"
        ] {
            let url = try #require(URL(string: raw))
            // 第二参数要的是 Comment?，变量不能隐式转换 —— 用插值字面量
            #expect(UpdateChecker.isTrustedDownloadURL(url), "\(raw)")
        }
    }

    @Test
    func rejectsPlainHTTP() throws {
        let url = try #require(URL(string: "http://github.com/sun/Seal-Releases/a.ipa"))
        #expect(UpdateChecker.isTrustedDownloadURL(url) == false)
    }

    @Test
    func mapsReleaseStatusesToActionableStates() {
        if case .latest? = UpdateChecker.result(forHTTPStatus: 404) {
            #expect(true)
        } else {
            Issue.record("A missing latest release should be treated as current")
        }
        #expect(UpdateChecker.failure(forHTTPStatus: 403) == .rateLimited)
        #expect(UpdateChecker.failure(forHTTPStatus: 429) == .rateLimited)
        #expect(UpdateChecker.failure(forHTTPStatus: 503) == .serviceUnavailable)
    }

    @Test
    func parsesStableReleasesInPublishedOrder() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/3188447354/MJorb-0.1.0/releases/tag/v0.1.30"/>
            <title>Seal v0.1.30</title>
            <content type="html">&lt;ul&gt;&lt;li&gt;修复更新检查&lt;/li&gt;&lt;/ul&gt;</content>
          </entry>
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/3188447354/MJorb-0.1.0/releases/tag/v1.3.0"/>
            <title>历史版本</title>
            <content type="html">旧版</content>
          </entry>
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/3188447354/MJorb-0.1.0/releases/tag/v0.1.31-rc.1"/>
            <title>预发布版本</title>
            <content type="html">预发布</content>
          </entry>
        </feed>
        """
        let releases = try #require(
            UpdateChecker.releaseEntries(
                from: Data(xml.utf8),
                repo: "3188447354/MJorb-0.1.0"
            )
        )

        #expect(releases.count == 2)
        #expect(releases[0].tag == "v0.1.30")
        #expect(releases[0].title == "Seal v0.1.30")
        #expect(releases[0].message == "修复更新检查")
        #expect(releases[1].tag == "v1.3.0")
    }

    @Test
    func acceptsNewerCrossSeriesAndUnboundedPatchVersions() throws {
        let highPatch = "9" + String(repeating: "0", count: 80)
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/3188447354/MJorb-0.1.0/releases/tag/v0.2.0"/>
            <title>次版本更新</title>
            <content type="html">跨次版本正式更新</content>
          </entry>
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/3188447354/MJorb-0.1.0/releases/tag/v0.1.\(highPatch)"/>
            <title>大补丁号</title>
            <content type="html">补丁号不设上限</content>
          </entry>
        </feed>
        """
        let releases = try #require(
            UpdateChecker.releaseEntries(
                from: Data(xml.utf8),
                repo: "3188447354/MJorb-0.1.0"
            )
        )

        #expect(releases.map(\.tag) == ["v0.2.0", "v0.1.\(highPatch)"])
        #expect(Version.compareIfValid(releases[0].tag, "0.1.31") == .orderedDescending)
        #expect(Version.compareIfValid(releases[1].tag, "0.1.31") == .orderedDescending)
    }

    @Test
    func onlyAppleThreePartASCIIVersionsAreAccepted() throws {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/3188447354/MJorb-0.1.0/releases/tag/v0.1.32.1"/>
            <title>四段版本</title>
          </entry>
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/3188447354/MJorb-0.1.0/releases/tag/v0.1.３３"/>
            <title>非 ASCII 数字</title>
          </entry>
        </feed>
        """
        let releases = try #require(
            UpdateChecker.releaseEntries(
                from: Data(xml.utf8),
                repo: "3188447354/MJorb-0.1.0"
            )
        )

        #expect(releases.isEmpty)
    }

    @Test
    func extractsOnlyTrustedGitHubReleaseAssets() {
        let baseURL = URL(string: "https://github.com/3188447354/MJorb-0.1.0/releases/expanded_assets/v0.1.30")!
        let html = """
        <a href="/3188447354/MJorb-0.1.0/releases/download/v0.1.30/Seal_0.1.30.ipa">Seal_0.1.30.ipa</a>
        <a href="/3188447354/MJorb-0.1.0/releases/download/v0.1.30/Seal_0.1.30.ipa.sha256">Seal_0.1.30.ipa.sha256</a>
        <a href="https://evil.example/Seal.ipa">untrusted</a>
        """
        let assets = UpdateChecker.releaseAssets(from: html, relativeTo: baseURL)

        #expect(UpdateChecker.ipaDownloadURL(from: assets)?.absoluteString
                == "https://github.com/3188447354/MJorb-0.1.0/releases/download/v0.1.30/Seal_0.1.30.ipa")
        #expect(UpdateChecker.sha256DownloadURL(from: assets)?.absoluteString
                == "https://github.com/3188447354/MJorb-0.1.0/releases/download/v0.1.30/Seal_0.1.30.ipa.sha256")
    }

    @Test
    func readsExactIPAAssetSizeFromGitHubReleaseMetadata() throws {
        let json = """
        {
          "assets": [
            {
              "name": "Seal_0.1.30.ipa",
              "browser_download_url": "https://github.com/3188447354/MJorb-0.1.0/releases/download/v0.1.30/Seal_0.1.30.ipa",
              "size": 27158118
            },
            {
              "name": "Seal_0.1.30.ipa.sha256",
              "browser_download_url": "https://github.com/3188447354/MJorb-0.1.0/releases/download/v0.1.30/Seal_0.1.30.ipa.sha256",
              "size": 78
            },
            {
              "name": "untrusted.ipa",
              "browser_download_url": "https://evil.example/untrusted.ipa",
              "size": 10
            }
          ]
        }
        """
        let assets = UpdateChecker.releaseAssets(fromGitHubAPI: Data(json.utf8))
        let ipaURL = try #require(UpdateChecker.ipaDownloadURL(from: assets))

        #expect(UpdateChecker.assetSize(for: ipaURL, in: assets) == 27_158_118)
        #expect(assets.count == 2)
    }

    @Test
    func rejectsMalformedReleaseFeed() {
        #expect(UpdateChecker.releaseEntries(from: Data("not Atom".utf8), repo: "3188447354/MJorb-0.1.0") == nil)
    }

    /// 核心：即使仓库名硬编码，响应里的直链也必须独立校验 host。
    @Test
    func rejectsForeignHosts() throws {
        let url = try #require(URL(string: "https://evil.example.com/Seal.ipa"))
        #expect(UpdateChecker.isTrustedDownloadURL(url) == false)
    }

    /// 多个 IPA 时不能靠 API 返回顺序决定装哪个 —— 那让「多加一个附件」成为投毒手法。
    @Test
    func multipleIPAAssetsYieldNoDirectLink() {
        let assets = [
            asset(name: "Seal.ipa", url: "https://github.com/a/one.ipa"),
            asset(name: "Seal-Other.ipa", url: "https://github.com/a/two.ipa")
        ]
        #expect(UpdateChecker.ipaDownloadURL(from: assets) == nil)
    }

    /// 不可信的附件要先被过滤掉，再判断「是否恰好一个」——
    /// 否则一个恶意附件 + 一个正常附件会被算成「多个」而静默降级，
    /// 或者反过来：恶意附件是唯一一个时直接被采用。
    @Test
    func untrustedAssetIsFilteredBeforeCounting() {
        let assets = [asset(name: "Seal.ipa", url: "https://evil.example.com/Seal.ipa")]
        #expect(UpdateChecker.ipaDownloadURL(from: assets) == nil)
    }

    @Test
    func theLoneTrustedIPABecomesTheDirectLink() {
        let assets = [
            asset(name: "notes.md", url: "https://github.com/a/notes.md"),
            asset(name: "Seal.ipa", url: "https://github.com/a/Seal.ipa")
        ]
        #expect(
            UpdateChecker.ipaDownloadURL(from: assets)?.absoluteString
                == "https://github.com/a/Seal.ipa"
        )
    }

    /// 交叉校验：声称的版本要与包内真实版本对得上（tag 允许带 v 前缀）。
    @Test
    func advertisedVersionMatchesTheIPAVersionIgnoringTheVPrefix() {
        #expect(UpdateChecker.advertisedVersion("v1.0.13", matchesIPAVersion: "1.0.13"))
        #expect(UpdateChecker.advertisedVersion("1.0.13", matchesIPAVersion: "1.0.13"))
    }

    /// 核心：声称是新版本、包里却是旧的 —— 典型的「资产被替换」。
    /// 只校验下载域名看不出这种情况（域名完全合法）。
    @Test
    func aMismatchedIPAVersionIsRejected() {
        #expect(UpdateChecker.advertisedVersion("1.0.13", matchesIPAVersion: "1.0.12") == false)
        #expect(UpdateChecker.advertisedVersion("2.0.0", matchesIPAVersion: "1.0.0") == false)
    }

    @Test
    func theLoneTrustedSHA256BecomesTheDirectLink() {
        let assets = [
            asset(name: "Seal.ipa", url: "https://github.com/a/Seal.ipa"),
            asset(name: "Seal.ipa.sha256", url: "https://github.com/a/Seal.ipa.sha256")
        ]
        #expect(
            UpdateChecker.sha256DownloadURL(from: assets)?.absoluteString
                == "https://github.com/a/Seal.ipa.sha256"
        )
    }

    @Test
    func multipleSHA256AssetsYieldNoDirectLink() {
        let assets = [
            asset(name: "Seal.ipa.sha256", url: "https://github.com/a/one.sha256"),
            asset(name: "Other.ipa.sha256", url: "https://github.com/a/two.sha256")
        ]
        #expect(UpdateChecker.sha256DownloadURL(from: assets) == nil)
    }

    @Test
    func untrustedSHA256AssetIsFilteredBeforeCounting() {
        let assets = [asset(name: "Seal.ipa.sha256", url: "https://evil.example.com/Seal.ipa.sha256")]
        #expect(UpdateChecker.sha256DownloadURL(from: assets) == nil)
    }

    @Test
    func expectedSHA256ReadsTheShasumToken() {
        let hex = "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"
        #expect(UpdateChecker.expectedSHA256(from: "\(hex)  Seal.ipa\n") == hex)
        #expect(UpdateChecker.expectedSHA256(from: "\(hex.uppercased())\tSeal.ipa") == hex)
    }

    @Test
    func malformedChecksumYieldsNil() {
        #expect(UpdateChecker.expectedSHA256(from: "abc123  Seal.ipa") == nil)
        #expect(UpdateChecker.expectedSHA256(from: "\(String(repeating: "g", count: 64))  Seal.ipa") == nil)
        #expect(UpdateChecker.expectedSHA256(from: "") == nil)
    }

    @Test
    func hashComparisonIgnoresCase() {
        let lower = "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"
        #expect(UpdateChecker.hashMatches(expected: lower, actual: lower.uppercased()))
        #expect(UpdateChecker.hashMatches(expected: lower, actual: String(repeating: "0", count: 64)) == false)
    }

    @Test
    func streamingSHA256MatchesTheKnownDigest() throws {
        let payload = Data("hello world".utf8)
        let url = FileManager.default.temporaryDirectory
            .appending(path: "seal-test-\(UUID().uuidString).bin")
        try payload.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(
            try AppFileStore.streamingSHA256(url: url)
                == "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9"
        )
    }

    private func asset(name: String, url: String) -> [String: Any] {
        ["name": name, "browser_download_url": url]
    }
}

private actor UpdateCheckLoadCounter {
    private(set) var value = 0

    func increment() { value += 1 }
}
