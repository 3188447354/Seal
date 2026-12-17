import Foundation
import Testing
@testable import Seal

struct RenewalRoundSummaryTests {
    @Test
    func batchHeaderShowsAllocatedNumberAndOmitsLegacyZero() {
        func message(_ number: Int) -> String {
            RenewalRoundSummary(roundNumber: number, triggerSource: .cellularShortcut, operation: .batchRenewal,
                startedAt: Date(), endedAt: Date(), items: []).humanReadableMessage()
        }
        #expect(message(17).contains("第17轮"))
        #expect(!message(0).contains("第0轮"))
    }

    @Test
    func singleSigningUsesTheSameCardGrammarAndRealSharedDurationAsBatchRenewal() {
        let summary = RenewalRoundSummary(
            roundNumber: 0,
            triggerSource: .manual,
            operation: .singleSigning,
            startedAt: Date(timeIntervalSince1970: 0),
            endedAt: Date(timeIntervalSince1970: 2.4),
            items: [
                RenewalRoundItem(
                    appName: "Demo",
                    outcome: .succeeded,
                    duration: 2.4,
                    profileExpirationDate: nil,
                    failureCode: nil,
                    failureReason: nil,
                    failureRecovery: nil
                )
            ]
        )

        let message = summary.humanReadableMessage()
        #expect(message.contains("▶ 签名 ·"))
        #expect(message.contains("✓ Demo 成功，用了2.4秒"))
        #expect(message.contains("■ 完成 · 共用2.4秒 · 1/1 成功"))
    }

    @Test
    func profileOnlyRoundReportsTheVerifiedActionAndDecodesLegacyItems() throws {
        let expiry = Date(timeIntervalSince1970: 1_900_000_000)
        let item = RenewalRoundItem(
            appName: "Demo", outcome: .succeeded, duration: 2, profileExpirationDate: expiry,
            failureCode: nil, failureReason: nil, failureRecovery: nil, profileOnly: true
        )
        let round = RenewalRoundSummary(
            roundNumber: 0, triggerSource: .manual, operation: .singleRenewal,
            startedAt: expiry.addingTimeInterval(-2), endedAt: expiry, items: [item]
        )
        #expect(round.humanReadableMessage().contains("Demo 描述文件已更新，有效期至"))
        let encoded = try JSONEncoder().encode(round)
        #expect(try JSONDecoder().decode(RenewalRoundSummary.self, from: encoded).items.first?.profileOnly == true)
        let oldItem = Data(#"{"appName":"Demo","outcome":"succeeded","duration":2}"#.utf8)
        #expect(try JSONDecoder().decode(RenewalRoundItem.self, from: oldItem).profileOnly == nil)
    }

    @Test
    func singleRenewalUsesTheSameCardGrammarAndRealSharedDurationAsBatchRenewal() {
        let summary = RenewalRoundSummary(
            roundNumber: 0,
            triggerSource: .manual,
            operation: .singleRenewal,
            startedAt: Date(timeIntervalSince1970: 0),
            endedAt: Date(timeIntervalSince1970: 3),
            items: [
                RenewalRoundItem(
                    appName: "Demo",
                    outcome: .failed,
                    duration: 3,
                    profileExpirationDate: nil,
                    failureCode: "SEAL-TEST-001",
                    failureReason: "设备未连接",
                    failureRecovery: "检查连接后重试"
                )
            ]
        )

        let message = summary.humanReadableMessage()
        #expect(message.contains("▶ 手动续签 ·"))
        #expect(message.contains("✗ Demo 失败，用了3秒"))
        #expect(message.contains("■ 完成 · 共用3秒 · 1失败"))
    }
}
