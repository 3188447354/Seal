import Foundation
import Testing
@testable import Seal

extension SigningCompatibilityTests {
    @Test func manualAndRecommendedGroupsResolveToOneCompatibleProfile() throws {
        typealias Cert = ImportedSigningCertificate
        let now = Date()
        func profile(_ group: String, phone: String = "PHONE", wifiEnabled: Bool = true,
                     team: String = "TEAM", lifetime: Double = 300) -> Cert.ProfileCandidate {
            let claims = Policy.snapshot([Policy.groups: [group], wifi: wifiEnabled,
                                          "application-identifier": team + ".org.example"])
            return .init(data: Data(group.utf8), binding: .init(
                bundleIdentifier: "org.example", profileUUID: nil, profileName: nil, teamIdentifier: team,
                creationDate: nil, expirationDate: now.addingTimeInterval(lifetime), certificateSerialNumbers: [],
                deviceIdentifiers: [phone], entitlements: claims
            ), distribution: .registeredDevices)
        }
        let first = profile("group.b")
        let alternative = profile("group.a", lifetime: 150)
        let candidates = [first, alternative, profile("group.expired", lifetime: -1),
                          profile("group.wrong", phone: "OTHER"), profile("group.other", team: "OTHER"),
                          profile("group.missing", wifiEnabled: false)]
        for device in [nil, "PHONE"] as [String?] {
            let set = Cert.GroupProfiles(bundleID: "org.example",
                requested: Policy.snapshot([Policy.groups: ["group.old"], wifi: true]),
                ranked: candidates, device: device, now: now)
            #expect(set.plan.options == ["group.a", "group.b"])
            let review = try #require(CertificateAppGroups.review([set.plan], mainID: "org.example",
                                                                 explicit: [:], previous: [:], occupied: []))
            let choice = try #require(review.suggestions["org.example"])
            #expect(choice == "group.a")
            #expect(set.profile(for: choice, now: now)?.data == alternative.data)
            #expect(set.profile(for: "group.b", now: now)?.data == first.data)
            #expect(set.profile(for: choice, now: now.addingTimeInterval(160)) == nil)
            #expect(set.profile(for: "group.other", now: now) == nil)
        }
        let exact = Cert.GroupProfiles(bundleID: "org.example", requested: Policy.snapshot([Policy.groups: ["group.b"]]),
                                       ranked: candidates, device: "PHONE", now: now)
        #expect(exact.plan.options == ["group.b"])
        #expect(exact.plan.planned(selecting: nil) == ["group.b"])
    }

    @Test func groupFallbackBreaksProfileTiesOnlyForAppsRequestingGroups() {
        typealias Cert = ImportedSigningCertificate
        let now = Date()
        func candidate(_ groups: [String], _ seconds: Double, device: String = "PHONE") -> Cert.ProfileCandidate {
            .init(data: Data(groups.joined().utf8), binding: .init(
                bundleIdentifier: "org.example", profileUUID: nil, profileName: nil, teamIdentifier: "TEAM",
                creationDate: nil, expirationDate: now.addingTimeInterval(seconds), certificateSerialNumbers: [],
                deviceIdentifiers: [device], entitlements: Policy.snapshot([Policy.groups: groups])
            ), distribution: .registeredDevices)
        }
        let plain = candidate([], 600)
        let spare = candidate(["group.new"], 120)
        let exact = candidate(["group.old"], 60)
        let candidates = [plain, spare, candidate(["group.old"], 900, device: "OTHER"), candidate(["group.old"], -5)]
        func selected(_ list: [Cert.ProfileCandidate], groups: [String]) -> Data? {
            Cert.rankedProfiles(list, bundleID: "org.example", requested: Policy.snapshot([Policy.groups: groups]),
                                device: "PHONE", now: now).first?.data
        }
        #expect(selected(candidates, groups: []) == plain.data)
        #expect(selected(candidates, groups: ["group.old"]) == spare.data)
        #expect(selected(candidates + [exact], groups: ["group.old"]) == exact.data)
        #expect(CertificateAppGroups.firstGroup(in: Policy.snapshot([Policy.groups: ["group.z", "group.a"]])) == "group.z")
    }
}
