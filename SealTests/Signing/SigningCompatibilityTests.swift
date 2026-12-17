import Foundation
import Testing
@testable import Seal

struct SigningCompatibilityTests {
    typealias Policy = SigningCompatibility
    let siri = "com.apple.developer.siri"
    let wifi = "com.apple.developer.networking.wifi-info"
    let domains = "com.apple.developer.associated-domains"
    let network = "com.apple.developer.networking.networkextension"

    @Test func portalOnlyRequestsAdvertisedMissingFeatures() {
        let input: Policy.Snapshot = [siri: .bool(true), wifi: .bool(true), domains: .array([.string("applinks:example.com")])]
        let all = Set(Policy.optionalFeatures.values)
        #expect(Policy.requestedFeatures(input, paid: false, advertised: all, enabled: []).isEmpty)
        #expect(Policy.requestedFeatures(input, paid: true, advertised: [], enabled: []).isEmpty)
        #expect(Policy.requestedFeatures(input, paid: true, advertised: all, enabled: all).isEmpty)
        #expect(Policy.requestedFeatures(input, paid: true, advertised: all, enabled: ["siri"]) == ["accessWiFiInformation", "associatedDomains"])
        #expect(Policy.requestedFeatures([siri: .bool(false), domains: .array([])], paid: true, advertised: all, enabled: []).isEmpty)
    }

    @Test func noDeclarationsDoNotInheritProfileCapabilities() {
        let profile: Policy.Plist = [siri: true, domains: ["*"], network: ["packet-tunnel-provider"], Policy.groups: ["group.test"]]
        let plan = Policy.plan(original: [:], authorized: profile, prepared: profile, requestedGroups: nil,
                               keepPacketTunnel: false, removedClip: false)
        #expect(plan.values.isEmpty)
        #expect(plan.omitted.isEmpty)
    }

    @Test func targetSpecificCapabilitiesAndRemovedClip() {
        let profile: Policy.Plist = [siri: true, domains: ["*"]]
        let request: Policy.Plist = [domains: ["appclips:example.com", "applinks:example.com"], wifi: true, siri: true]
        let plan = Policy.plan(original: request, authorized: profile, prepared: [:], requestedGroups: nil,
                               keepPacketTunnel: false, removedClip: true)
        #expect(plan.values[domains] as? [String] == ["applinks:example.com"])
        #expect(plan.values[siri] as? Bool == true)
        #expect(plan.omitted == [wifi])
        #expect(Policy.invalidKeys(Policy.snapshot(plan.values), profile: Policy.snapshot(profile)).isEmpty)
    }

    @Test func partialGroupAuthorizationAndKeychainOrder() {
        let groups = Policy.groups
        let keychain = Policy.keychain
        let rules: Policy.Plist = [groups: ["group.a", "group.b", "group.extra"], keychain: ["TEAM000001.*"]]
        let plan = Policy.plan(original: [:], authorized: rules, prepared: rules,
                               requestedGroups: ["group.b", "group.a", "group.no"], keepPacketTunnel: false,
                               removedClip: false, importedKeychain: ["TEAM000001.z", "TEAM000001.a", "OTHER.id"])
        #expect(plan.values[groups] as? [String] == ["group.a", "group.b"])
        #expect(plan.values[keychain] as? [String] == ["TEAM000001.z", "TEAM000001.a"])
        #expect(plan.omitted == [groups, keychain])
    }

    @Test func renewalRequiresEveryValueIncludingIdentity() {
        let old: Policy.Snapshot = [Policy.keychain: .array([.string("TEAM000001.app")]), siri: .bool(true),
            domains: .array([.string("applinks:example.com"), .string("applinks:example.org")])]
        let new: Policy.Snapshot = [Policy.keychain: .array([.string("TEAM000002.*")]),
            domains: .array([.string("applinks:example.com")])]
        #expect(Policy.invalidKeys(old, profile: new) == old.keys.sorted())
        #expect(Policy.invalidKeys(old, profile: old).isEmpty)
        #expect(Policy.coverage(old, profile: old) > Policy.coverage(old, profile: new))
    }

    @Test func sealTunnelNeedsAnExplicitGrant() {
        for granted in [true, false] {
            let profile: Policy.Plist = [network: granted ? ["packet-tunnel-provider", "other"] : ["other"]]
            let plan = Policy.plan(original: [:], authorized: profile, prepared: profile, requestedGroups: nil,
                                   keepPacketTunnel: true, removedClip: false)
            #expect((plan.values[network] as? [String]) == (granted ? ["packet-tunnel-provider"] : nil))
        }
    }

    @Test func widgetDoesNotReplaceDefaultKeychain() {
        let plan = Policy.plan(original: [:], authorized: [Policy.keychain: ["TEAM000001.*"]],
                               prepared: ["application-identifier": "TEAM000001.app"],
                               requestedGroups: nil, keepPacketTunnel: false, removedClip: false,
                               importedKeychain: [], additionalKeychain: ["TEAM000001.widget", "TEAM000001.app"])
        #expect(plan.values[Policy.keychain] as? [String] == ["TEAM000001.app", "TEAM000001.widget"])
    }

    @Test func tunnelRequiresExplicitAuthorization() {
        let plan = Policy.plan(original: [:], authorized: [network: ["*"]], prepared: [:],
                               requestedGroups: nil, keepPacketTunnel: true, removedClip: false)
        #expect(plan.values[network] == nil)
        #expect(plan.omitted == [network])
    }
}

extension SigningCompatibilityTests {
    @Test func appGroupsRequireAnExactOrExplicitChoice() throws {
        let ids = (1...5).map { "group.example.\($0)" }
        let profile = Policy.snapshot([Policy.groups: Array(ids.reversed())])
        let target = CertificateAppGroups(bundleID: "app.one", original: ["group.original"], profile: profile)
        #expect(target.options == ids)
        #expect(target.planned(selecting: nil) == [])
        let chosen = try #require(target.planned(selecting: ids[2]))
        #expect(chosen == [ids[2]])
        let plan = Policy.plan(original: [Policy.groups: ["group.original"]], authorized: [Policy.groups: ids],
                               prepared: [:], requestedGroups: chosen, keepPacketTunnel: false, removedClip: false)
        #expect(plan.values[Policy.groups] as? [String] == chosen)
        #expect(target.planned(selecting: "group.unknown") == nil)
    }

    @Test func undeclaredGroupCanBeAddedWithoutPropagatingToExtensions() {
        let group = "group.demo.shared"
        let profile = Policy.snapshot([Policy.groups: [group]])
        let choices: CertificateAppGroups.Choices = ["app": group, "app.share": group]
        for id in ["app", "app.share", "app.widget"] {
            let target = CertificateAppGroups(bundleID: id, original: [], profile: profile)
            #expect(target.planned(selecting: choices[id]) == (id == "app.widget" ? [] : [group]))
        }
        let changed = CertificateAppGroups(bundleID: "app", original: [],
                                            profile: Policy.snapshot([Policy.groups: ["group.different"]]))
        #expect(changed.planned(selecting: choices["app"]) == nil)
    }

    @Test func appGroupsRejectTemplatesAndMissingGrants() {
        for grants in [[], ["*"], ["group.*"], ["group.", "invalid"]] {
            let item = CertificateAppGroups(bundleID: "app", original: [],
                                             profile: Policy.snapshot([Policy.groups: grants]))
            #expect(item.options.isEmpty)
            #expect(item.planned(selecting: "*") == nil)
            #expect(item.planned(selecting: "group.guess") == nil)
        }
    }

    @Test func appGroupMetadataPreservesMatchesAndUnrelatedValues() {
        let target = CertificateAppGroups(bundleID: "app.files", original: ["group.keep", "group.old"],
                                          profile: Policy.snapshot([Policy.groups: ["group.keep", "group.new"]]))
        #expect(target.planned(selecting: nil) == ["group.keep"])
        #expect(target.planned(selecting: "group.keep") == ["group.keep"])
        let key = "NSExtensionFileProviderDocumentGroup"
        for old in ["group.keep", "group.old", "group.unrelated"] {
            var info: [String: Any] = ["NSExtension": [key: old], "unrelated": old]
            target.updateMetadata(&info, selected: "group.new")
            #expect(info["ALTAppGroups"] as? [String] == ["group.new", "group.keep"])
            #expect(info["unrelated"] as? String == old)
            #expect((info["NSExtension"] as? [String: String])?[key] == (old == "group.old" ? "group.new" : old))
        }
    }

    @Test func selectedGroupStaysFirstWithoutLeakingUnapprovedGroups() {
        let groups = ["group.a", "group.z"]
        let plan = Policy.plan(original: [:], authorized: [Policy.groups: groups], prepared: [:],
                               requestedGroups: groups, keepPacketTunnel: false, removedClip: false,
                               preferredGroup: "group.z")
        #expect(plan.values[Policy.groups] as? [String] == ["group.z", "group.a"])
        #expect(CertificateAppGroups.ordered(groups, first: "group.other") == groups)
        #expect(!CertificateAppGroups.matchesSignature(groups, expected: groups, preferred: "group.z"))
    }

    @Test func signatureReadbackRequiresExactlyThePlannedGroups() {
        #expect(CertificateAppGroups.matchesSignature(nil, expected: []))
        #expect(CertificateAppGroups.matchesSignature(["group.b", "group.a"], expected: ["group.a", "group.b"]))
        #expect(!CertificateAppGroups.matchesSignature(nil, expected: ["group.a"]))
        #expect(!CertificateAppGroups.matchesSignature(["group.b"], expected: ["group.a"]))
        #expect(!CertificateAppGroups.matchesSignature(["group.a", "group.b"], expected: ["group.a"]))
    }
}

extension SigningCompatibilityTests {
    private func target(_ id: String, _ original: String, _ options: [String]) -> CertificateAppGroups {
        .init(bundleID: id, original: original.isEmpty ? [] : [original],
              profile: Policy.snapshot([Policy.groups: options]))
    }

    @Test func recommendationUsesOnlyAvailableGroupsAndConfirmsBeforeWriting() throws {
        let ids = (1...5).map { "group.example.\($0)" }
        let main = target("app", "group.original", ids.reversed())
        let review = try #require(CertificateAppGroups.review([main], mainID: "app", explicit: [:],
                                                              previous: [:], occupied: [ids[0]]))
        #expect(review.suggestions == ["app": ids[1]])
        #expect(review.accepts(review.suggestions))
        #expect(review.accepts([:]))
        #expect(!review.accepts(["app": "group.unauthorized"]))
        #expect(!review.accepts(["app.other": ids[1]]))
        #expect(main.planned(selecting: nil) == [])
        for selection in [review.suggestions, ["app": ids[4]]] {
            let approved = try #require(selection["app"])
            var info: [String: Any] = [:]
            main.updateMetadata(&info, selected: approved)
            #expect(info["ALTAppGroups"] as? [String] == [approved])
            let plan = Policy.plan(original: [Policy.groups: main.original], authorized: [Policy.groups: ids],
                                   prepared: [:], requestedGroups: main.planned(selecting: approved),
                                   keepPacketTunnel: false, removedClip: false, preferredGroup: approved)
            #expect(plan.values[Policy.groups] as? [String] == [approved])
            #expect(!CertificateAppGroups.matchesSignature([ids[2]], expected: [approved], preferred: approved))
        }
    }

    @Test func sharedOriginalUsesCommonGrantAndRespectsExplicitTarget() throws {
        let main = target("app", "group.old", ["group.a", "group.b", "group.c"])
        let ext = target("app.ext", "group.old", ["group.b", "group.c"])
        let unrelated = target("app.other", "", ["group.c"])
        let targets = [ext, unrelated, main]
        let auto = try #require(CertificateAppGroups.review(targets, mainID: "app", explicit: [:],
                                                            previous: ["app": "group.c"], occupied: []))
        #expect(auto.suggestions == ["app": "group.c", "app.ext": "group.c"])
        let manual = try #require(CertificateAppGroups.review(targets, mainID: "app", explicit: ["app": "group.b"],
                                                              previous: ["app": "group.c"], occupied: []))
        #expect(manual.suggestions == ["app.ext": "group.b"])
        #expect(!manual.accepts(["app": "group.c"]))
        #expect(!manual.accepts(["app.ext": "group.a"]))
        #expect(!manual.accepts(["app.other": "group.c"]))
    }

    @Test func suggestionsKeepIndependentContainersDistinctRegardlessOfEnumerationOrder() throws {
        let a = target("a", "group.a", ["group.1", "group.2"])
        let b = target("b", "group.b", ["group.1", "group.3"])
        let c = target("c", "group.c", ["group.1", "group.3"])
        for list in [[a, b, c], [c, a, b]] {
            let review = try #require(CertificateAppGroups.review(list, mainID: "a", explicit: [:],
                                                                  previous: [:], occupied: []))
            #expect(Set(review.suggestions.values) == ["group.1", "group.2", "group.3"])
            #expect(review.suggestions["a"] == "group.2")
        }
    }

    @Test func mainGroupChangesFollowUntouchedSharedExtensionsOnly() throws {
        let main = target("app", "group.old", ["group.a", "group.b", "group.c"])
        let ext = target("app.ext", "group.old", ["group.a", "group.b"])
        let other = target("app.other", "group.other", ["group.d"])
        let review = try #require(CertificateAppGroups.review([main, ext, other], mainID: "app",
                                                              explicit: [:], previous: [:], occupied: []))
        var choices = review.suggestions
        var edited: Set<String> = []
        review.select("group.b", for: "app", choices: &choices, edited: &edited)
        #expect(choices == ["app": "group.b", "app.ext": "group.b", "app.other": "group.d"])
        review.select("group.c", for: "app", choices: &choices, edited: &edited)
        #expect(choices["app.ext"] == nil)
        review.select("group.a", for: "app.ext", choices: &choices, edited: &edited)
        review.select("group.b", for: "app", choices: &choices, edited: &edited)
        #expect(choices["app.ext"] == "group.a")
        review.select(nil, for: "app.ext", choices: &choices, edited: &edited)
        review.select("group.a", for: "app", choices: &choices, edited: &edited)
        #expect(choices["app.ext"] == nil)
        #expect(review.accepts(choices))
    }

    @Test func noActionableOptionsDoNotPauseOrSuppressOtherTargets() throws {
        let main = target("app", "group.old", ["group.available"])
        let ext = target("app.ext", "group.old", [])
        let expired = CertificateAppGroups(bundleID: "app.old", original: ["group.old"],
            profile: Policy.snapshot([Policy.groups: ["group.old", "group.extra"]]), allowsSelection: false)
        #expect(expired.planned(selecting: nil) == ["group.old"])
        #expect(expired.planned(selecting: "group.extra") == nil)
        #expect(CertificateAppGroups.review([ext, expired], mainID: "app", explicit: [:],
                                            previous: [:], occupied: []) == nil)
        let review = try #require(CertificateAppGroups.review([main, ext], mainID: "app",
                                                              explicit: [:], previous: [:], occupied: []))
        #expect(review.suggestions == ["app": "group.available"])
        #expect(review.accepts(review.suggestions))
    }

    @Test func missingGrantNeverFabricatesGroupsOrBlocksContinuing() throws {
        let empty = target("app", "group.old", ["*", "group.*"])
        let denied = target("app.other", "group.new", [])
        let taken = target("app.busy", "group.busy", ["group.taken"])
        let review = try #require(CertificateAppGroups.review([empty, denied, taken], mainID: "app",
                                                              explicit: [:], previous: [:], occupied: ["group.taken"]))
        #expect(review.suggestions.isEmpty)
        #expect(review.accepts([:]))
        #expect(!review.accepts(["app.other": "group.taken"]))
        #expect(review.accepts(["app.busy": "group.taken"]))
        let incompatible = [target("main", "group.shared", ["group.a"]), target("ext", "group.shared", ["group.b"])]
        #expect(CertificateAppGroups.review(incompatible, mainID: "main", explicit: [:],
                                            previous: [:], occupied: [])?.suggestions.isEmpty == true)
    }

    @Test func exactUndeclaredAndManualDoNotTriggerReview() {
        let exact = target("app", "group.a", ["group.a", "group.b"])
        let ext = target("app.ext", "", ["group.a"])
        let manual = target("app.helper", "group.missing", ["group.a"])
        #expect(CertificateAppGroups.review([exact, ext, manual], mainID: "app",
                                            explicit: ["app.helper": "group.a"], previous: [:], occupied: []) == nil)
        #expect(exact.planned(selecting: nil) == ["group.a"])
        #expect(ext.planned(selecting: nil) == [])
        #expect(manual.restorable(["app": "group.a"]) == nil)
        #expect(manual.restorable(["app.helper": "group.b"]) == nil)
        #expect(manual.restorable(["app.helper": "group.a"]) == "group.a")
        #expect(exact.restorable(["app": "group.b"]) == nil)
    }

    @Test func resettingAutomaticOrChangingSelectionResignsCachedPackage() {
        let saved = ["app": "group.a"]
        #expect(CertificateAppGroups.permitsCachedSelection(nil, saved: [:]))
        #expect(CertificateAppGroups.permitsCachedSelection(saved, saved: saved))
        #expect(!CertificateAppGroups.permitsCachedSelection([:], saved: [:]))
        #expect(!CertificateAppGroups.permitsCachedSelection([:], saved: saved))
        #expect(!CertificateAppGroups.permitsCachedSelection(["app": "group.b"], saved: saved))
    }
}
