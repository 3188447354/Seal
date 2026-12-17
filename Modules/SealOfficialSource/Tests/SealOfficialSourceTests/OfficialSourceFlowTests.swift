import Foundation
import XCTest
import CryptoKit
@testable import SealOfficialSource

private func decode<T: Decodable>(_ text: String) throws -> T { try JSONDecoder().decode(T.self, from: Data(text.utf8)) }

private actor MemoryOrders: OfficialSourceOrderStoring {
    var orders: [OfficialSourceOrder] = []
    var fails = false
    var writes = 0
    var failAfter: Int?
    func load() -> [OfficialSourceOrder] { orders }
    func save(_ value: [OfficialSourceOrder]) throws {
        writes += 1
        if fails || failAfter.map({ writes > $0 }) == true { throw OfficialSourceError("storage failed") }
        orders = value
    }
    func failWrites() { fails = true }
    func failAfterPreflight() { failAfter = 1 }
}

private actor FixtureService: OfficialSourceServing {
    var statusFails = false
    func setStatusFailure(_ value: Bool) { statusFails = value }
    var paid = false
    var cancelled = false
    var cancelFails = false
    var active = false
    var reject = false
    var created = 0
    var redeemed = 0
    var entitlementFailure: String?
    var pendingCreate = false
    var qrFails = false
    var retryCount = 0
    var lastType = "wxpay"
    var planCount = 0
    var plansFail = false
    func plans() throws -> OfficialSourcePlans {
        planCount += 1
        if plansFail { throw OfficialSourceError("plans unavailable") }
        return try decode(#"{"ok":true,"name":"Fixture","enabled":true,"plans":[{"id":"90","name":"服务端套餐","days":90,"price":"17.23"}],"paymentMethods":[{"type":"alipay","name":"支付宝"},{"type":"wxpay","name":"微信支付"}],"defaultType":"wxpay","paymentMode":"qr"}"#)
    }
    func create(days: Int, type: String) throws -> OfficialSourceOrder {
        created += 1
        lastType = type
        if type == "alipay" {
            return try decode(#"{"order":"E-SYNTHETIC-1","days":90,"price":"17.23","type":"alipay","paymentKind":"redirect","payURL":"https://pay.example.test/checkout"}"#)
        }
        if pendingCreate {
            return try decode(#"{"order":"E-SYNTHETIC-1","days":90,"price":"17.23","type":"wxpay","paymentKind":"pending","payURL":""}"#)
        }
        return try decode(#"{"order":"E-SYNTHETIC-1","days":90,"price":"17.23","type":"wxpay","paymentKind":"qr","qrcode":"weixin://fixture"}"#)
    }
    func retry(order: String) throws -> OfficialSourceOrder {
        retryCount += 1
        if qrFails { throw OfficialSourceError("QR unavailable") }
        if lastType == "alipay" {
            return try decode(#"{"order":"E-SYNTHETIC-1","type":"alipay","paymentKind":"qr","qrcode":"https://qr.alipay.test/fixture","urlscheme":"alipays://platformapi/startapp?appId=20000067"}"#)
        }
        return try decode(#"{"order":"E-SYNTHETIC-1","type":"wxpay","paymentKind":"qr","qrcode":"weixin://fixture"}"#)
    }
    func usePendingQR(fails: Bool) { pendingCreate = true; qrFails = fails }
    func failPlans() { plansFail = true }
    func status(order: String) throws -> OfficialSourceOrder {
        if statusFails { throw URLError(.networkConnectionLost) }
        return try decode(paid ? #"{"order":"E-SYNTHETIC-1","status":"paid","code":"SYNTHETIC-CARD"}"# : #"{"order":"E-SYNTHETIC-1","status":"pending"}"#)
    }
    func cancel(order: String) throws -> OfficialSourceOrder {
        if cancelFails { throw OfficialSourceError("cancel unavailable") }
        if paid { return try decode(#"{"order":"E-SYNTHETIC-1","status":"paid","code":"SYNTHETIC-CARD"}"#) }
        cancelled = true
        return try decode(#"{"order":"E-SYNTHETIC-1","status":"cancelled"}"#)
    }
    func failCancel() { cancelFails = true }
    func redeem(code: String, device: String) throws -> OfficialSourceRedemption {
        redeemed += 1
        if reject { return try decode(#"{"ok":false,"code":0,"msg":"卡密已删除"}"#) }
        active = true
        return try decode(#"{"ok":true,"code":0,"msg":"ok","expires":2000000000}"#)
    }
    func entitlement(device: String) throws -> OfficialSourceEntitlement {
        if let entitlementFailure { throw OfficialSourceError("Unavailable", code: entitlementFailure) }
        return OfficialSourceEntitlement(ok: true, active: active, expires: active ? 2_000_000_000 : nil)
    }
    func failEntitlement(_ code: String) { entitlementFailure = code }
    func clearEntitlementFailure() { entitlementFailure = nil }
    func markPaid() { paid = true }
    func removeGrant() { active = false }
    func rejectCodes() { reject = true }
    func applications() -> [OfficialSourceApplication] {
        [.init(id: "fixture-app", name: "Fixture", version: "1.0", detail: "", iconURL: nil, locked: !active, downloadable: active)]
    }
}

private actor CancellingCatalogFixture {
    private var requests = 0
    func read() throws -> [OfficialSourceApplication] {
        requests += 1
        if requests > 1 { throw URLError(.cancelled) }
        return [.init(id: "catalog", name: "Fixture", version: "1", detail: "", iconURL: nil, locked: false, downloadable: true)]
    }
}

private actor PaidCatalogGate {
    private var blocked = false
    private var waiters: [CheckedContinuation<[OfficialSourceApplication], Never>] = []
    func block() { blocked = true }
    func read() async -> [OfficialSourceApplication] {
        if !blocked { return [] }
        return await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        blocked = false
        let pending = waiters; waiters = []
        for continuation in pending { continuation.resume(returning: []) }
    }
}

private actor PurchaseDevice {
    var value: String?
    func set(_ id: String?) { value = id }
}

final class OfficialSourceFlowTests: XCTestCase {
    @MainActor
    func testPurchaseAndRetryRecheckCurrentDevice() async {
        let reader = PurchaseDevice()
        let service = FixtureService()
        let model = OfficialSourceViewModel(dependencies: .init(
            service: service, orderStore: MemoryOrders(), readDeviceIdentifier: { await reader.value }))
        await model.refresh()
        XCTAssertFalse(model.canPurchase)
        await reader.set("verified-device")
        await model.refresh()
        XCTAssertTrue(model.canPurchase)
        await reader.set(nil)
        let rejected = await model.purchase()
        XCTAssertFalse(rejected)
        let created = await service.created
        XCTAssertEqual(created, 0)
        await reader.set("verified-device")
        await model.refresh()
        let success = await model.purchase()
        XCTAssertTrue(success)
        let attempts = await service.retryCount
        await reader.set(nil)
        await model.retryPayment()
        let after = await service.retryCount
        XCTAssertEqual(attempts, after)
        XCTAssertFalse(model.canPurchase)
    }

    @MainActor
    func testPaidResultDoesNotWaitForSlowApplicationCatalog() async {
        let service = FixtureService()
        let gate = PaidCatalogGate()
        let m = OfficialSourceViewModel(dependencies: .init(service: service, orderStore: MemoryOrders(),
            loadCatalog: { _ in await gate.read() }, readDeviceIdentifier: { "synthetic-device" }))
        await m.refresh()
        _ = await m.purchase()
        await gate.block()
        await service.markPaid()
        var returned = false
        let checking = Task { await m.checkOrder(silent: true); returned = true }
        for _ in 0..<1_000 {
            if returned { break }
            await Task.yield()
        }
        XCTAssertTrue(returned, "Confirmed payment must finish while catalog read remains blocked")
        XCTAssertEqual(m.currentOrder?.redeemed, true)
        XCTAssertEqual(m.entitlement?.expires, 2_000_000_000)
        XCTAssertFalse(m.isBusy)
        await gate.release()
        await checking.value
    }

    @MainActor
    func testCachedMetadataAppearsImmediatelyAndSurvivesFailedRefreshWithoutGrant() async {
        let cached = OfficialSourceApplication(id: "cached", name: "Cached", version: "1", detail: "", iconURL: nil, locked: true, downloadable: false)
        let m = OfficialSourceViewModel(dependencies: .init(service: FixtureService(),
            initialCatalog: [cached], loadCatalog: { _ in throw URLError(.notConnectedToInternet) },
            readDeviceIdentifier: { "synthetic-device" }))
        XCTAssertEqual(m.catalog.first?.id, "cached")
        XCTAssertNil(m.entitlement)
        await m.refresh()
        XCTAssertEqual(m.catalog.first?.id, "cached")
        XCTAssertFalse(m.catalog[0].downloadable)
        XCTAssertEqual(m.entitlement?.active, false)
        XCTAssertNotNil(m.catalogError)
    }

    @MainActor
    func testCatalogFailureDoesNotDiscardConfirmedDeviceGrant() async throws {
        let service = FixtureService()
        _ = try await service.redeem(code: "fixture", device: "synthetic-device")
        let model = OfficialSourceViewModel(dependencies: .init(service: service,
            loadCatalog: { _ in throw URLError(.badServerResponse) },
            readDeviceIdentifier: { "synthetic-device" }))
        await model.refresh()
        XCTAssertEqual(model.entitlement?.active, true)
        XCTAssertEqual(model.entitlement?.expires, 2_000_000_000)
        XCTAssertNotNil(model.catalogError)
    }

    @MainActor
    func testSilentPaymentPollingRecoversAfterTransientFailure() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh()
        _ = await m.purchase()
        await service.setStatusFailure(true)
        await m.checkOrder(silent: true)
        XCTAssertNil(m.message)
        XCTAssertFalse(m.isBusy)
        await service.setStatusFailure(false)
        await service.markPaid()
        await m.checkOrder(silent: true)
        XCTAssertEqual(m.currentOrder?.redeemed, true)
        XCTAssertEqual(m.entitlement?.active, true)
    }

    @MainActor
    func testCancelledRefreshKeepsPreviouslyConfirmedAccessAndCatalogWithoutAlert() async throws {
        let service = FixtureService()
        _ = try await service.redeem(code: "fixture", device: "synthetic-device")
        let catalog = CancellingCatalogFixture()
        let model = OfficialSourceViewModel(dependencies: .init(service: service,
            loadCatalog: { _ in try await catalog.read() },
            readDeviceIdentifier: { "synthetic-device" }))
        await model.refresh()
        XCTAssertEqual(model.catalog.count, 1)
        XCTAssertEqual(model.entitlement?.active, true)
        await model.refresh()
        XCTAssertEqual(model.catalog.count, 1)
        XCTAssertEqual(model.entitlement?.active, true)
        XCTAssertNil(model.catalogError)
        XCTAssertNil(model.message)
        XCTAssertFalse(model.isRefreshing)
    }

    @MainActor
    func testEntryLoadsOnceAndPlanFailureDoesNotHideCatalog() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await service.failPlans()
        await m.loadOnEntry(); await m.loadOnEntry()
        let count = await service.planCount
        XCTAssertEqual(count, 1); XCTAssertEqual(m.catalog.count, 1)
        XCTAssertFalse(m.isRefreshing)
    }
    @MainActor
    func testWeChatQRFailurePreservesCreatedOrderAndRetriesSameOrder() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh(); await service.usePendingQR(fails: true)
        let success = await m.purchase()
        XCTAssertTrue(success); XCTAssertEqual(m.currentOrder?.order, "E-SYNTHETIC-1")
        let saved = await store.load(); XCTAssertEqual(saved.first?.order, "E-SYNTHETIC-1")
        await service.usePendingQR(fails: false); await m.retryPayment()
        XCTAssertEqual(m.currentOrder?.paymentKind, "qr")
        let created = await service.created; XCTAssertEqual(created, 1)
        let retries = await service.retryCount; XCTAssertEqual(retries, 2)
    }
    @MainActor
    func testAlipayPullsQRInsteadOfRedirectingToWebCashier() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh(); m.selectedMethod = "alipay"
        let success = await m.purchase()
        XCTAssertTrue(success)
        XCTAssertEqual(m.currentOrder?.paymentKind, "qr")
        XCTAssertEqual(m.currentOrder?.qrcode, "https://qr.alipay.test/fixture")
        XCTAssertEqual(m.currentOrder?.urlscheme, "alipays://platformapi/startapp?appId=20000067")
        let retries = await service.retryCount; XCTAssertEqual(retries, 1)
    }
    @MainActor
    private func model(_ service: FixtureService, _ store: MemoryOrders) -> OfficialSourceViewModel {
        .init(dependencies: .init(service: service, orderStore: store,
            loadCatalog: { _ in await service.applications() },
            readDeviceIdentifier: { "synthetic-device-0001" }))
    }
    @MainActor
    func testServerPricingPendingPaidRedeemAndDeletion() async throws {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh()
        XCTAssertEqual(m.selectedPlan?.price, "17.23")
        XCTAssertEqual(m.selectedMethod, "wxpay"); XCTAssertTrue(m.canPurchase)
        await m.purchase(); XCTAssertEqual(m.currentOrder?.order, "E-SYNTHETIC-1")
        let stored = await store.load(); XCTAssertEqual(stored.count, 1)
        await m.checkOrder()
        let before = await service.redeemed; XCTAssertEqual(before, 0)
        XCTAssertEqual(m.entitlement?.active, false)
        await service.markPaid(); await m.checkOrder()
        XCTAssertEqual(m.currentOrder?.redeemed, true); XCTAssertEqual(m.entitlement?.active, true)
        await m.refresh()
        XCTAssertEqual(m.catalog.first?.locked, false)
        await m.checkOrder()
        let after = await service.redeemed; XCTAssertEqual(after, 1, "Paid polling must not repeatedly redeem")
        await service.removeGrant(); await m.refresh()
        XCTAssertEqual(m.entitlement?.active, false); XCTAssertEqual(m.catalog.first?.locked, true)
    }
    @MainActor
    func testRestartRestoresOriginalOrderAndRedeemsAfterCallback() async throws {
        let service = FixtureService(); let store = MemoryOrders()
        let first = model(service, store); await first.refresh(); await first.purchase()
        let second = model(service, store); await second.refresh()
        XCTAssertEqual(second.currentOrder?.order, first.currentOrder?.order)
        await service.markPaid(); await second.checkOrder()
        let count = await service.created; XCTAssertEqual(count, 1)
        XCTAssertEqual(second.currentOrder?.redeemed, true)
    }
    @MainActor
    func testManualRedemptionKeepsServerExpiryWhenFollowUpRefreshFailsAndClearsStaleSuccess() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh()
        await service.failEntitlement("UNAVAILABLE")
        let success = await m.redeem("  synthetic-card  ")
        XCTAssertTrue(success)
        XCTAssertEqual(m.redemptionResult?.expires, 2_000_000_000)
        // 兑换响应已确认授权；后续授权查询失败时保留该状态，并标记为上次确认结果。
        XCTAssertEqual(m.entitlement?.active, true)
        XCTAssertEqual(m.entitlement?.expires, 2_000_000_000)
        XCTAssertTrue(m.isEntitlementStale)
        m.resetRedemptionResult()
        XCTAssertNil(m.redemptionResult)
        await service.rejectCodes()
        let rejected = await m.redeem("synthetic-card")
        XCTAssertFalse(rejected)
        XCTAssertNil(m.redemptionResult, "失败的兑换不能复用上一张卡密的成功结果")
        XCTAssertEqual(m.cardStatus, .disabled)
    }

    @MainActor
    func testEntitlementRefreshFailureKeepsConfirmedGrantAndRecovers() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh()
        _ = await m.redeem("synthetic-card")
        XCTAssertEqual(m.entitlement?.active, true)
        XCTAssertFalse(m.isEntitlementStale)

        await service.failEntitlement("SERVICE_DOWN")
        await m.refresh(forceCatalogRefresh: true)
        XCTAssertEqual(m.entitlement?.active, true)
        XCTAssertEqual(m.entitlement?.expires, 2_000_000_000)
        XCTAssertTrue(m.isEntitlementStale)

        await service.clearEntitlementFailure()
        await m.refresh(forceCatalogRefresh: true)
        XCTAssertEqual(m.entitlement?.active, true)
        XCTAssertFalse(m.isEntitlementStale)
    }
    @MainActor
    func testCancellationIsPersistedAndAllowsAnotherOrder() async throws {
        let service = FixtureService(); let store = MemoryOrders()
        let m = model(service, store)
        await m.refresh(); _ = await m.purchase()
        let cancelled = await m.cancelOrder(try XCTUnwrap(m.currentOrder))
        XCTAssertTrue(cancelled)
        XCTAssertEqual(m.currentOrder?.status, "cancelled")
        XCTAssertNil(m.payableOrder)
        let saved = await store.load()
        XCTAssertEqual(saved.first?.status, "cancelled")
    }
    @MainActor
    func testDeletionProtectsPaidAndRedeemedOrders() async throws {
        let service = FixtureService(); let store = MemoryOrders()
        let expired: OfficialSourceOrder = try decode(#"{"order":"E-SYNTHETIC-1","status":"pending","expiresAt":1}"#)
        try await store.save([expired])
        let m = model(service, store); await m.refresh()
        await service.markPaid()
        await m.deleteOrder(expired)
        XCTAssertEqual(m.orders.count, 1)
        XCTAssertEqual(m.orders.first?.redeemed, true)
        await m.deleteOrder(try XCTUnwrap(m.orders.first))
        XCTAssertEqual(m.orders.count, 1)
    }
    @MainActor
    func testRemovedUnpaidOrderReappearsIfPaymentArrivesLater() async throws {
        let service = FixtureService(); let store = MemoryOrders()
        let expired: OfficialSourceOrder = try decode(#"{"order":"E-SYNTHETIC-1","status":"pending","expiresAt":1}"#)
        try await store.save([expired])
        let m = model(service, store); await m.refresh()
        await m.deleteOrder(expired)
        XCTAssertEqual(m.orders.first?.removedFromHistory, true)
        XCTAssertNil(m.currentOrder)
        await service.markPaid()
        await m.refreshPendingOrders()
        XCTAssertEqual(m.orders.first?.removedFromHistory, false)
        XCTAssertEqual(m.orders.first?.redeemed, true)
    }
    @MainActor
    func testFailedCancellationDoesNotRemoveHistory() async throws {
        let service = FixtureService(); let store = MemoryOrders()
        let expired: OfficialSourceOrder = try decode(#"{"order":"E-SYNTHETIC-1","status":"pending","expiresAt":1}"#)
        try await store.save([expired]); await service.failCancel()
        let m = model(service, store); await m.refresh()
        await m.deleteOrder(expired)
        XCTAssertEqual(m.orders.count, 1)
        XCTAssertNotEqual(m.orders.first?.removedFromHistory, true)
        XCTAssertNotNil(m.message)
    }
    @MainActor
    func testExpiredPendingOrderIsNotRestoredOrGivenAnotherPaymentCode() async throws {
        let service = FixtureService(); let store = MemoryOrders()
        let expired: OfficialSourceOrder = try decode(#"{"order":"E-SYNTHETIC-1","createdAt":1,"expiresAt":2,"status":"pending"}"#)
        try await store.save([expired])
        let m = model(service, store)
        await m.refresh()
        XCTAssertNil(m.currentOrder)
        m.selectOrder(expired)
        await m.checkOrder()
        await m.retryPayment()
        let retries = await service.retryCount
        XCTAssertEqual(retries, 0, "查询历史订单不能为已超时订单补拉支付二维码")
    }
    @MainActor
    func testCatalogOrderCheckDoesNotRequestFailingGatewayQRCode() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await service.usePendingQR(fails: true)
        await m.refresh()
        _ = await m.purchase()
        m.message = nil
        let before = await service.retryCount
        await m.checkOrder()
        let after = await service.retryCount
        XCTAssertEqual(after, before)
        XCTAssertNil(m.message, "浏览目录时的订单检查不应触发网关二维码失败弹窗")
        await m.checkOrder(recoverPayment: true)
        let explicitlyRecovered = await service.retryCount
        XCTAssertEqual(explicitlyRecovered, before + 1)
        XCTAssertNotNil(m.message)
    }
    @MainActor
    func testCodeZeroDoesNotOverrideFailedRedemption() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh(); await service.rejectCodes()
        let success = await m.redeem("synthetic-card")
        XCTAssertFalse(success); XCTAssertEqual(m.message, "卡密已删除")
        XCTAssertEqual(m.entitlement?.active, false)
    }
    @MainActor
    func testCannotCreatePaymentWhenPrivateStorageFails() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh(); await store.failWrites(); await m.purchase()
        let count = await service.created; XCTAssertEqual(count, 0)
        XCTAssertNotNil(m.message)
    }
    @MainActor
    func testConcurrentPurchaseOnlyCreatesOneOrder() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh()
        let first = Task { await m.purchase() }
        await m.purchase(); await first.value
        let count = await service.created
        XCTAssertEqual(count, 1)
    }
    @MainActor
    func testPostCreationStorageFailureHidesPayableInformationButKeepsOrderNumber() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await m.refresh(); await store.failAfterPreflight(); await m.purchase()
        XCTAssertEqual(m.currentOrder?.order, "E-SYNTHETIC-1")
        XCTAssertNil(m.currentOrder?.qrcode); XCTAssertNil(m.currentOrder?.payURL)
        XCTAssertNil(m.orders.first?.qrcode)
        XCTAssertNotNil(m.message)
    }
    @MainActor
    func testLegacyServerWithoutExpiryEndpointStillLoadsCatalog() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await service.failEntitlement("INVALID_ACTION"); await m.refresh()
        XCTAssertEqual(m.catalog.count, 1); XCTAssertNil(m.entitlement)
        XCTAssertNil(m.message); XCTAssertNil(m.catalogError)
    }
    @MainActor
    func testAccessServiceFailureIsNotTreatedAsAnUnsupportedEndpoint() async {
        let service = FixtureService(); let store = MemoryOrders(); let m = model(service, store)
        await service.failEntitlement("SERVICE_DOWN"); await m.refresh()
        XCTAssertEqual(m.catalog.count, 1); XCTAssertNil(m.catalogError)
        XCTAssertNil(m.entitlement); XCTAssertNotNil(m.message)
    }
}

private actor WireFixture {
    private var requests: [URLRequest] = []
    private let status: Int
    private let body: String
    init(status: Int = 200, body: String) { self.status = status; self.body = body }
    func send(_ request: URLRequest) -> (Data, URLResponse) {
        requests.append(request)
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    func last() -> URLRequest? { requests.last }
}

final class OfficialSourceAPITests: XCTestCase {
    func testPaymentDisplayRequiresExactGatewayQuoteOrConfirmedReceipt() throws {
        let estimate: OfficialSourceOrder = try decode(#"{"order":"fixture","price":"1.00","submittedAmount":"0.95","payAmount":"1.00","estimatedPayMin":"0.95","estimatedPayMax":"1.00","payAmountConfirmed":false}"#)
        XCTAssertNil(estimate.paymentDisplayAmount)
        let quote: OfficialSourceOrder = try decode(#"{"order":"fixture","quotedPayAmount":"0.98"}"#)
        let merged = estimate.merging(quote)
        XCTAssertEqual(merged.paymentDisplayAmount, "0.98")
        XCTAssertEqual(OfficialSourceMoney.discount(original: merged.price, payable: merged.paymentDisplayAmount), "¥0.02")
        let paid: OfficialSourceOrder = try decode(#"{"order":"fixture","payAmount":"0.99","payAmountConfirmed":true}"#)
        XCTAssertEqual(merged.merging(paid).paymentDisplayAmount, "0.99")
        let malformed: OfficialSourceOrder = try decode(#"{"order":"fixture","quotedPayAmount":"0.98abc"}"#)
        XCTAssertNil(malformed.paymentDisplayAmount)
    }

    func testURLSessionCancellationIsNormalizedButTimeoutIsStillReported() async {
        for code in [URLError.Code.cancelled, .timedOut] {
            let api = OfficialSourceAPI(baseURL: URL(string: "https://repo.example.test")!, transport: { _ in
                throw URLError(code)
            })
            do { _ = try await api.plans(); XCTFail("Request must throw") }
            catch is CancellationError { XCTAssertEqual(code, .cancelled) }
            catch { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
        }
    }

    func testQueryRoutesPreserveSelectorAndStatusArguments() async throws {
        let wire = WireFixture(body: #"{"ok":true,"order":"E-QUERY","status":"pending","expires":0}"#)
        let api = OfficialSourceAPI(baseURL: URL(string: "https://repo.example.test")!, useQueryRoutes: true, transport: { await wire.send($0) })
        _ = try await api.status(order: "E-QUERY")
        let status = await wire.last()
        XCTAssertEqual(status?.url?.path, "/")
        let args = URLComponents(url: status!.url!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertTrue(args.contains(.init(name:"payment",value:nil)))
        XCTAssertTrue(args.contains(.init(name:"action",value:"status")))
        XCTAssertTrue(args.contains(.init(name:"order",value:"E-QUERY")))
        _ = try await api.redeem(code: "SYNTHETIC", device: "synthetic-device-0001")
        let redeem = await wire.last()
        XCTAssertEqual(redeem?.url?.absoluteString, "https://repo.example.test/?appstore")
        XCTAssertEqual(redeem?.httpMethod, "POST")
    }
    func testPHPServerContractWithSyntheticPaymentCallback() async throws {
        guard let value = ProcessInfo.processInfo.environment["SEAL_PHP_TEST_BASE"], let local = URL(string: value) else {
            throw XCTSkip("Set SEAL_PHP_TEST_BASE for isolated PHP contract validation")
        }
        let api = OfficialSourceAPI(baseURL: URL(string: "https://repo.example.test")!, transport: { request in
            var forwarded = request
            var parts = URLComponents(url: local, resolvingAgainstBaseURL: false)!
            parts.path = request.url!.path
            parts.percentEncodedQuery = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.percentEncodedQuery
            forwarded.url = parts.url
            return try await URLSession.shared.data(for: forwarded)
        })
        let plans = try await api.plans()
        XCTAssertEqual(plans.paymentMethods.map(\.type), ["alipay", "wxpay"])
        let plan = try XCTUnwrap(plans.plans.first(where: { $0.days == 30 }))
        let order = try await api.create(days: plan.days, type: "wxpay")
        XCTAssertFalse(order.order.isEmpty); XCTAssertEqual(order.price, plan.price)
        let pending = try await api.status(order: order.order); XCTAssertEqual(pending.status, "pending")
        var callback = ["pid":"test_pid", "type":"wxpay", "out_trade_no":order.order,
                        "trade_no":"synthetic-swift-contract", "money":plan.price, "trade_status":"TRADE_SUCCESS"]
        let canonical = callback.keys.sorted().map { $0 + "=" + callback[$0]! }.joined(separator: "&")
        callback["sign"] = Insecure.MD5.hash(data: Data((canonical + "test_key").utf8)).map { String(format: "%02x", $0) }.joined()
        callback["sign_type"] = "MD5"
        var body = URLComponents()
        body.queryItems = callback.map { URLQueryItem(name: $0.key, value: $0.value) }
        var notify = URLRequest(url: local.appendingPathComponent("payment").appending(queryItems: [.init(name:"action", value:"notify")]))
        notify.httpMethod = "POST"; notify.httpBody = Data(body.percentEncodedQuery!.utf8)
        notify.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let (confirmation, response) = try await URLSession.shared.data(for: notify)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(data: confirmation, encoding: .utf8), "success")
        let paid = try await api.status(order: order.order); XCTAssertEqual(paid.status, "paid")
        let code = try XCTUnwrap(paid.code)
        let device = "synthetic-swift-contract-device"
        let redemption = try await api.redeem(code: code, device: device); XCTAssertTrue(redemption.ok)
        let access = try await api.entitlement(device: device); XCTAssertTrue(access.active)
        XCTAssertEqual(access.expires, redemption.expires)
    }
    func testCreateDoesNotSubmitClientAmountAndPreserves502Order() async throws {
        let wire = WireFixture(status: 502, body: #"{"ok":false,"code":"GATEWAY_ERROR","order":"E-ORIGINAL","days":90,"price":"17.23","type":"wxpay"}"#)
        let api = OfficialSourceAPI(baseURL: URL(string: "https://repo.example.test")!, transport: { await wire.send($0) })
        let order = try await api.create(days: 90, type: "wxpay")
        XCTAssertEqual(order.order, "E-ORIGINAL")
        let recorded = await wire.last()
        let request = try XCTUnwrap(recorded)
        XCTAssertEqual(request.url?.path, "/payment")
        let object = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as! [String: Any]
        XCTAssertEqual(Set(object.keys), ["action", "days", "type"])
        XCTAssertNil(object["price"]); XCTAssertNil(object["money"])
        let retry = try await api.retry(order: order.order)
        XCTAssertEqual(retry.order, order.order)
        let retriedRequest = await wire.last()
        let retryBody = try JSONSerialization.jsonObject(with: XCTUnwrap(retriedRequest?.httpBody)) as! [String: Any]
        XCTAssertEqual(retryBody["action"] as? String, "qr")
        XCTAssertEqual(retryBody["order"] as? String, "E-ORIGINAL")
        XCTAssertEqual(Set(retryBody.keys), ["action", "order"])
    }
    func testRedemptionUsesPOSTAndBooleanResult() async throws {
        let wire = WireFixture(body: #"{"ok":false,"code":0,"msg":"卡密已删除"}"#)
        let api = OfficialSourceAPI(baseURL: URL(string: "https://repo.example.test")!, transport: { await wire.send($0) })
        let result = try await api.redeem(code: "SYNTHETIC", device: "synthetic-device-0001")
        XCTAssertFalse(result.ok)
        let request = await wire.last()
        XCTAssertEqual(request?.httpMethod, "POST"); XCTAssertEqual(request?.url?.path, "/appstore")
        XCTAssertNil(request?.url?.query)
    }
}

final class SourceListEndHintTests: XCTestCase {
    func testOnlyPullingUpAtLastPageBottomShowsHint() {
        var state = SourceListEndHintState()
        state.update(offset: 100, remaining: -15, dragging: true, velocityY: -80, reachedLastPage: false)
        XCTAssertFalse(state.isVisible)
        state.update(offset: 100, remaining: 20, dragging: true, velocityY: -80, reachedLastPage: true)
        XCTAssertFalse(state.isVisible)
        state.update(offset: 100, remaining: -15, dragging: true, velocityY: -80, reachedLastPage: true)
        XCTAssertTrue(state.isVisible)
        XCTAssertEqual(state.pullDistance, 15)
        state.update(offset: 105, remaining: -20, dragging: true, velocityY: 0, reachedLastPage: true)
        XCTAssertTrue(state.isVisible)
        state.update(offset: 100, remaining: -15, dragging: true, velocityY: 80, reachedLastPage: true)
        XCTAssertFalse(state.isVisible, "下拉回看必须立即隐藏")
        state.update(offset: 100, remaining: -15, dragging: false, velocityY: -80, reachedLastPage: true)
        XCTAssertFalse(state.isVisible, "惯性和程序滚动不能触发")
        state.update(offset: 0, remaining: -15, dragging: true, velocityY: -80, reachedLastPage: true)
        XCTAssertFalse(state.isVisible, "顶部刷新不能触发底部提示")
    }
}
