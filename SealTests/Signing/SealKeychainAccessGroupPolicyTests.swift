import Testing
@testable import Seal

struct SealKeychainAccessGroupPolicyTests {
    private let team = "TEAM123456"

    @Test
    func boxGroupsContainBareAndOneThrough127() {
        let groups = SealKeychainAccessGroupPolicy.boxGroups(teamIdentifier: team)

        #expect(groups.count == 128)
        #expect(groups.first == "TEAM123456.com.mjorb.seal.box.shared")
        #expect(groups[1] == "TEAM123456.com.mjorb.seal.box.shared.1")
        #expect(groups.last == "TEAM123456.com.mjorb.seal.box.shared.127")
        #expect(!groups.contains("TEAM123456.com.mjorb.seal.box.shared.0"))
    }

    @Test
    func runningGroupsStayFirstAndInOrderBeforeAuthorizedBoxGroups() {
        let running = [
            "TEAM123456.com.mjorb.seal.TEAM123456",
            "TEAM123456.com.mjorb.seal.widget-shared"
        ]

        let merged = SealKeychainAccessGroupPolicy.mergedGroups(
            runningGroups: running,
            teamIdentifier: team,
            authorizedRules: ["TEAM123456.*"]
        )

        #expect(Array(merged.prefix(2)) == running)
        #expect(merged.count == running.count + 128)
        #expect(merged[2] == "TEAM123456.com.mjorb.seal.box.shared")
        #expect(merged.last == "TEAM123456.com.mjorb.seal.box.shared.127")
    }

    @Test
    func alreadyPresentBoxGroupsAreNotDuplicatedOrMoved() {
        let running = [
            "TEAM123456.com.mjorb.seal",
            "TEAM123456.com.mjorb.seal.box.shared.7",
            "TEAM123456.com.mjorb.seal.box.shared.7"
        ]

        let merged = SealKeychainAccessGroupPolicy.mergedGroups(
            runningGroups: running,
            teamIdentifier: team,
            authorizedRules: ["TEAM123456.*"]
        )

        #expect(Array(merged.prefix(2)) == Array(running.prefix(2)))
        #expect(merged.count == 2 + 127)
        #expect(merged.filter { $0.hasSuffix(".box.shared.7") }.count == 1)
    }

    @Test
    func emptyRunningGroupsStillProduceDeterministicAuthorizedBoxGroups() {
        let merged = SealKeychainAccessGroupPolicy.mergedGroups(
            runningGroups: [],
            teamIdentifier: team,
            authorizedRules: ["TEAM123456.*"]
        )

        #expect(merged.count == 128)
        #expect(merged.first == "TEAM123456.com.mjorb.seal.box.shared")
    }

    @Test
    func unauthorizedBoxGroupsAreNotAppended() {
        let running = ["TEAM123456.com.mjorb.seal"]

        #expect(SealKeychainAccessGroupPolicy.mergedGroups(
            runningGroups: running,
            teamIdentifier: team,
            authorizedRules: []
        ) == running)
        #expect(SealKeychainAccessGroupPolicy.mergedGroups(
            runningGroups: running,
            teamIdentifier: team,
            authorizedRules: ["OTHERTEAM1.*", "TEAM123456.com.other.app"]
        ) == running)
    }

    @Test
    func explicitAuthorizedSubsetIsAppendedInBoxOrder() {
        let running = ["TEAM123456.com.mjorb.seal"]
        let merged = SealKeychainAccessGroupPolicy.mergedGroups(
            runningGroups: running,
            teamIdentifier: team,
            authorizedRules: [
                "TEAM123456.com.mjorb.seal.box.shared.127",
                "TEAM123456.com.mjorb.seal.box.shared.1"
            ]
        )

        #expect(merged == running + [
            "TEAM123456.com.mjorb.seal.box.shared.1",
            "TEAM123456.com.mjorb.seal.box.shared.127"
        ])
    }

    @Test
    func invalidTeamIdentifierDoesNotInventGroups() {
        #expect(SealKeychainAccessGroupPolicy.boxGroups(teamIdentifier: "").isEmpty)
        #expect(SealKeychainAccessGroupPolicy.boxGroups(teamIdentifier: "TEAM.123456").isEmpty)
        #expect(SealKeychainAccessGroupPolicy.mergedGroups(
            runningGroups: ["TEAM123456.com.mjorb.seal"],
            teamIdentifier: "TEAM.*",
            authorizedRules: ["*"]
        ) == ["TEAM123456.com.mjorb.seal"])
    }
}
