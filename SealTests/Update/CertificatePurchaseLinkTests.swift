import Foundation
import Testing
@testable import Seal

struct CertificatePurchaseLinkTests {
    private func configuration(_ value: Any?) throws -> SealClientConfiguration {
        var links: [String: Any] = [:]
        links["certificate_purchase"] = value
        let json = try JSONSerialization.data(withJSONObject: [
            "schema_version": 1, "announcements": [], "links": links
        ])
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(SealClientConfiguration.self, from: json)
    }

    @Test
    func acceptsRemoteHTTPSLinkWithQuery() throws {
        let address = "https://example.org/cert?source=seal"
        let config = try configuration(address)
        #expect(config.certificatePurchaseURL?.absoluteString == address)
    }

    @Test
    func obsoleteSupportLinksDoNotAffectPurchaseOrAnnouncements() throws {
        let json = #"""
        {
          "schemaVersion": 1,
          "announcements": [{"id":"sample","title":"Title","body":"Body","link":"https://example.org/news"}],
          "links": {"help":false,"status":{},"certificatePurchase":"https://example.org/cert"}
        }
        """#
        let config = try JSONDecoder().decode(SealClientConfiguration.self, from: Data(json.utf8))
        #expect(config.certificatePurchaseURL?.absoluteString == "https://example.org/cert")
        #expect(config.announcements.first?.detailURL?.absoluteString == "https://example.org/news")
    }

    @Test
    func hidesMissingClearedAndInvalidAddresses() throws {
        let values: [Any?] = [nil, NSNull(), "", "http://example.org", "https://user@example.org",
                              "https://example.org:8443", "https://bad url", "seal://purchase",
                              "https://example.org/" + String(repeating: "x", count: 2048)]
        for value in values {
            let config = try configuration(value)
            #expect(config.certificatePurchaseURL == nil)
        }
    }
}
