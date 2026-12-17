import Combine
import Foundation

/// Main-actor feature state. Device identity is read-only; server responses alone
/// establish pricing, paid status and entitlement. Signing is never invoked here.
@MainActor
public final class OfficialSourceViewModel: ObservableObject {
    public enum DeviceStatus: Equatable, Sendable {
        case checking, recognized, unavailable

        public var title: String {
            switch self {
            case .checking: "正在识别"
            case .recognized: "已识别当前设备"
            case .unavailable: "设备信息待确认"
            }
        }
    }

    @Published public private(set) var deviceStatus: DeviceStatus = .checking
    @Published public private(set) var catalog: [OfficialSourceApplication] = []
    @Published public private(set) var catalogRevision = 0
    @Published public private(set) var catalogCategories: [String] = []
    @Published public private(set) var categoryOrder: [String] = []
    @Published public private(set) var configuration: OfficialSourcePlans?
    @Published public private(set) var orders: [OfficialSourceOrder] = []
    @Published public private(set) var currentOrder: OfficialSourceOrder?
    @Published public private(set) var entitlement: OfficialSourceEntitlement?
    @Published public private(set) var isBusy = false
    @Published public private(set) var isRefreshing = false
    @Published public private(set) var isManualRefreshing = false
    @Published public private(set) var catalogError: String?
    @Published public private(set) var hasReadFailure = false
    @Published public private(set) var isInitialCatalogLoading = false
    @Published public var message: String?
    @Published public private(set) var redemptionResult: OfficialSourceRedemption?
    @Published public private(set) var cardStatus: OfficialSourceCardStatus?
    @Published public private(set) var isEntitlementStale = false
    @Published public var selectedPlanID: String?
    @Published public var selectedMethod = ""
    private let dependencies: OfficialSourceDependencies
    private var postPaymentCatalogTask: Task<Void, Never>?
    private var readFailureCollectionDepth = 0
    private var collectedReadFailure = false
    private var isReading = false
    public var deviceIdentifier: String? { device }
    private var device: String?
    private var restored = false
    /// 历史订单一次性清空的时间点：早于该时间的记录不再出现在「历史订单」。
    @Published public private(set) var historyClearedBefore: Int?
    /// 本次启动需要连同本地订单存储一起清空（只执行一次）。
    private var shouldPurgeStoredOrders = false
    public var selectedPlan: OfficialSourcePlan? { configuration?.plans.first { $0.id == selectedPlanID } }
    public var canPurchase: Bool {
        configuration?.enabled == true && selectedPlan != nil
            && configuration?.paymentMethods.contains(where: { $0.type == selectedMethod }) == true
            && deviceStatus == .recognized && !isBusy && !isRefreshing
    }

    public init(dependencies: OfficialSourceDependencies) {
        self.dependencies = dependencies
        self.catalog = dependencies.initialCatalog
        self.catalogCategories = Self.categoryNames(in: dependencies.initialCatalog)
        self.categoryOrder = dependencies.initialCategoryOrder
        // 一次性清理官方源订单记录：本次首次启动时清空本地订单存储，
        // 并把清理时间点之后的订单视为有效记录，早于该时间的服务端订单也不再恢复。
        let key = "OfficialSource.historyClearedAt"
        let purgeKey = "OfficialSource.ordersPurgedAt.v2"
        if UserDefaults.standard.bool(forKey: purgeKey) == false {
            let now = Int(Date().timeIntervalSince1970)
            UserDefaults.standard.set(now, forKey: key)
            UserDefaults.standard.set(true, forKey: purgeKey)
            historyClearedBefore = now
            shouldPurgeStoredOrders = true
        } else if let stored = UserDefaults.standard.object(forKey: key) as? Int {
            historyClearedBefore = stored
        } else {
            let now = Int(Date().timeIntervalSince1970)
            UserDefaults.standard.set(now, forKey: key)
            historyClearedBefore = now
        }
    }

    public func refreshDevice() async {
        guard !isReading else { return }
        isReading = true
        defer { isReading = false }
        let identifier = await dependencies.readDeviceIdentifier()
        guard !Task.isCancelled else { return }
        let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentDevice = trimmed?.isEmpty == false ? trimmed : nil
        if device != currentDevice {
            entitlement = nil
            isEntitlementStale = false
        }
        device = currentDevice
        deviceStatus = currentDevice != nil ? .recognized : .unavailable
    }

    private var loadedOnEntry = false
    public func restoreCachedCatalog() async {
        guard catalog.isEmpty else { return }
        let cached = await dependencies.restoreCachedCatalog()
        guard catalog.isEmpty, !Task.isCancelled else { return }
        applyCatalog(cached)
    }

    public func restoreCatalogAccess() async {
        await refreshDevice()
        guard let device, !Task.isCancelled else { return }
        if let cached = dependencies.readCachedEntitlement(device),
           cached.ok, cached.active,
           let expires = cached.expires, expires == 0 || expires > Int(Date().timeIntervalSince1970) {
            entitlement = cached
            isEntitlementStale = false
            return
        }
        // No catalog request: ask only for the grant on first entry or after expiry.
        if let access = try? await loadEntitlement(), self.device == device, !Task.isCancelled {
            await applyEntitlement(access)
        }
    }

    func catalogAvailability(for app: OfficialSourceApplication) -> OfficialSourceApplication {
        guard app.locked, let entitlement, entitlement.ok, entitlement.active,
              let expires = entitlement.expires,
              expires == 0 || expires > Int(Date().timeIntervalSince1970) else { return app }
        return OfficialSourceApplication(
            id: app.id, name: app.name, version: app.version, detail: app.detail, iconURL: app.iconURL,
            locked: false, downloadable: !app.version.isEmpty, category: app.category, updatedAt: app.updatedAt
        )
    }

    public func loadOnEntry() async {
        guard !loadedOnEntry else { return }
        loadedOnEntry = true
        beginReadFailureCollection()
        defer { endReadFailureCollection(discard: Task.isCancelled) }
        await refresh()
        if Task.isCancelled { loadedOnEntry = false; return }
        // `refresh()` already fetched entitlement and catalog. Only reconcile order
        // statuses here; repeating `refreshAccess()` produced duplicate failures.
        await refreshPendingOrders(refreshAccessAfterwards: false)
    }

    public func refresh(forceCatalogRefresh: Bool = false, showProgress: Bool = false) async {
        guard !isRefreshing, !isBusy, let service = dependencies.service else { return }
        beginReadFailureCollection()
        defer { endReadFailureCollection(discard: Task.isCancelled) }
        isRefreshing = true
        isManualRefreshing = showProgress
        defer {
            isRefreshing = false
            isManualRefreshing = false
        }
        async let plans: Void = loadPlans(service)
        await refreshDevice()
        await restoreLocalOrdersIfNeeded()
        // Order history is a secondary recovery path. Load it beside the catalog
        // and entitlement so a slow order-history response cannot delay the page.
        async let orderRestore: Void = restoreServerOrders()
        await refreshAccess(forceCatalogRefresh: forceCatalogRefresh)
        await orderRestore
        await plans
    }

    private var isLoadingAccountDetails = false
    public func loadAccountDetails() async {
        guard !isLoadingAccountDetails, !isRefreshing, let service = dependencies.service else { return }
        isLoadingAccountDetails = true
        defer { isLoadingAccountDetails = false }
        beginReadFailureCollection()
        defer { endReadFailureCollection(discard: Task.isCancelled) }
        async let plans: Void = loadPlans(service)
        await refreshDevice()
        await restoreLocalOrdersIfNeeded()
        async let orders: Void = restoreServerOrders()
        await refreshEntitlement()
        await orders
        await plans
    }

    private func restoreLocalOrdersIfNeeded() async {
        do {
            if !restored, let store = dependencies.orderStore {
                if shouldPurgeStoredOrders {
                    // 一次性清理：直接清空本地订单，避免旧订单继续参与状态轮询。
                    try? await store.save([])
                    shouldPurgeStoredOrders = false
                    orders = []
                } else {
                    orders = try await store.load()
                }
                currentOrder = orders.first { $0.removedFromHistory != true && !isFinished($0) }
                restored = true
            }
        } catch { reportReadFailure() }
    }

    /// 本机订单库用于离线打开；服务端副本负责跨卸载恢复，并同步已付款/已兑换状态。
    private func restoreServerOrders() async {
        guard let device, let service = dependencies.service, let store = dependencies.orderStore else { return }
        do {
            let minimumCreatedAt = historyClearedBefore ?? 0
            let remote = try await service.orders(device: device)
                // 清理时间点之前的服务端订单不再恢复，避免本地删除后被重新拉回。
                .filter { ($0.createdAt ?? 0) > minimumCreatedAt }
            // 清理时间点之前的本地/服务端订单都已被过滤，这里仍需落盘一次，
            // 把旧记录从本机订单库中真正删掉。
            guard !Task.isCancelled else { return }
            var mergedByID: [String: OfficialSourceOrder] = [:]
            for localOrder in orders where (localOrder.createdAt ?? 0) > minimumCreatedAt {
                mergedByID[localOrder.id] = localOrder
            }
            for serverOrder in remote {
                if let local = mergedByID[serverOrder.id] {
                    mergedByID[serverOrder.id] = local.merging(serverOrder)
                } else {
                    mergedByID[serverOrder.id] = serverOrder
                }
            }
            let merged = mergedByID.values.sorted {
                if ($0.createdAt ?? 0) != ($1.createdAt ?? 0) {
                    return ($0.createdAt ?? 0) > ($1.createdAt ?? 0)
                }
                return $0.id > $1.id
            }
            try await store.save(merged)
            orders = merged
            if let currentID = currentOrder?.id, let restoredOrder = merged.first(where: { $0.id == currentID }) {
                currentOrder = restoredOrder
            } else {
                currentOrder = merged.first { $0.removedFromHistory != true && !isFinished($0) }
            }
        } catch {
            // 订单恢复是增强路径；网络不可用时继续使用本机 Keychain 副本。
        }
    }

    private func loadPlans(_ service: any OfficialSourceServing) async {
        do {
            let plans = try await service.plans()
            try Task.checkCancellation()
            configuration = plans
            if !plans.plans.contains(where: { $0.id == selectedPlanID }) { selectedPlanID = plans.plans.first?.id }
            if !plans.paymentMethods.contains(where: { $0.type == selectedMethod }) { selectedMethod = plans.defaultType }
        } catch is CancellationError { return }
        catch { configuration = nil; reportReadFailure() }
    }

    private func refreshAccess(forceCatalogRefresh: Bool = false) async {
        catalogError = nil
        isInitialCatalogLoading = catalog.isEmpty
        defer { isInitialCatalogLoading = false }
        // 授权与目录独立结算：第三方源加密失败不能清掉已确认的套餐有效期。
        let catalogLoader = forceCatalogRefresh ? dependencies.refreshCatalog : dependencies.loadCatalog
        async let catalogRead = catalogLoader(device)
        await refreshEntitlement()
        do {
            let nextCatalog = try await catalogRead
            try Task.checkCancellation()
            applyCatalog(nextCatalog)
        } catch is CancellationError { return }
        catch let error as URLError where error.code == .cancelled { return }
        catch {
            catalogError = error.localizedDescription
            if currentOrder?.redeemed != true { reportReadFailure() }
        }
    }

    private func refreshEntitlement() async {
        do {
            let nextEntitlement = try await loadEntitlement()
            try Task.checkCancellation()
            await applyEntitlement(nextEntitlement)
        } catch is CancellationError { return }
        catch let error as URLError where error.code == .cancelled { return }
        catch {
            if entitlement != nil { isEntitlementStale = true }
            reportReadFailure()
        }
    }

    public func checkWhenEntitlementExpires() async {
        guard let snapshot = entitlement, snapshot.active,
              let expires = snapshot.expires, expires > 0 else { return }
        do {
            let delay = Double(expires) - Date().timeIntervalSince1970
            if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
            try Task.checkCancellation()
            guard entitlement == snapshot else { return }
        } catch { return }
        await refreshEntitlement()
    }

    private func applyCatalog(_ next: [OfficialSourceApplication]) {
        if next != catalog {
            catalog = next
            catalogRevision &+= 1
            catalogCategories = Self.categoryNames(in: next)
        }
        let order = dependencies.readCategoryOrder()
        if order != categoryOrder { categoryOrder = order }
    }

    private static func categoryNames(in catalog: [OfficialSourceApplication]) -> [String] {
        Array(Set(catalog.compactMap(\.category)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "全部" && $0 != "最近更新" && $0 != "免费" && $0 != "公告" }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func loadEntitlement() async throws -> OfficialSourceEntitlement? {
        guard let device, let service = dependencies.service else { return nil }
        do { return try await service.entitlement(device: device) }
        catch let error as OfficialSourceError where error.code == "INVALID_ACTION" { return nil }
    }

    private func persist(_ order: OfficialSourceOrder, select: Bool = true) async throws {
        guard let store = dependencies.orderStore else { throw OfficialSourceError("暂时无法保存订单，请稍后重试。") }
        let next = [order] + orders.filter { $0.id != order.id }
        do {
            try await store.save(next)
            orders = next
            if select || currentOrder?.id == order.id { currentOrder = order }
        } catch {
            // Keep the recoverable number in memory, but never offer an unsaved
            // payable QR/link. Retrying status/QR can save this same order later.
            var recoverable = order
            recoverable.paymentKind = nil; recoverable.qrcode = nil
            recoverable.payURL = nil; recoverable.urlscheme = nil
            orders = [recoverable] + orders.filter { $0.id != order.id }
            currentOrder = recoverable
            throw OfficialSourceError("订单 \(order.order) 尚未保存成功。请保留订单号并重试原订单，暂勿付款或重复下单。")
        }
    }

    /// 未超时的待支付订单。存在时不再创建新订单，避免重复下单。
    public var payableOrder: OfficialSourceOrder? {
        orders.first { $0.redeemed != true && $0.status != "paid" && $0.status != "cancelled" && !isOrderExpired($0) }
    }

    // A displayed plan or a saved order is not proof of current device access.
    func confirmPurchaseDevice() async -> Bool {
        let previous = device
        guard !isReading else { return false }
        await refreshDevice()
        guard !Task.isCancelled, device != nil, previous == nil || previous == device else {
            if !Task.isCancelled { message = device == nil ? "请先绑定设备或完成配对。" : "设备已变更，请刷新后重试。" }
            return false
        }
        return true
    }

    @discardableResult
    public func purchase() async -> Bool {
        guard !isBusy, await confirmPurchaseDevice(), canPurchase, let plan = selectedPlan, let device,
              let service = dependencies.service,
              let store = dependencies.orderStore else { return false }
        if let pending = payableOrder {
            currentOrder = pending
            message = "已有待支付订单，请先完成支付或等待订单超时。"
            return false
        }
        isBusy = true; defer { isBusy = false }
        do {
            // Verify private storage before creating a payable order.
            try await store.save(orders)
            var order = try await service.create(days: plan.days, type: selectedMethod, device: device)
            order.isRenewal = entitlement?.active == true
            try await persist(order)
            // 微信与支付宝都向网关拉取二维码，在应用内扫码付款，不打开网页收银台。
            do {
                let payment = try await service.retry(order: order.order)
                let merged = order.merging(payment)
                try await persist(merged)
                let hasPayment = merged.qrcode?.isEmpty == false
                    || merged.qrImageURL?.isEmpty == false || merged.urlscheme?.isEmpty == false
                if !hasPayment {
                    message = "订单已保存，暂未获取到支付信息，请重试此订单。"
                }
            } catch {
                // The order itself is saved; a QR failure must not trigger a new order.
                message = "订单已保存，暂未获取到支付信息，请重试此订单。"
            }
            return true
        } catch { message = error.localizedDescription + " 请先检查已有订单，勿重复下单。"; return false }
    }

    public func selectOrder(_ order: OfficialSourceOrder) { currentOrder = order }
    public func clearCurrentOrder() { currentOrder = nil }

    public func retryPayment() async {
        guard !isBusy, let order = currentOrder, let service = dependencies.service else { return }
        isBusy = true; defer { isBusy = false }
        guard await confirmPurchaseDevice() else { return }
        do {
            // Status can reveal a callback received while the payment app was open.
            let latest = order.merging(try await service.status(order: order.order))
            try await persist(latest)
            if latest.status == "paid" { try await applyPaid(latest); return }
            guard latest.status != "cancelled", !isOrderExpired(latest) else { return }
            let payment = try await service.retry(order: order.order)
            try await persist(latest.merging(payment))
            if payment.paymentKind == nil { throw OfficialSourceError("原订单支付信息仍未取得，请稍后重试。") }
        } catch { message = error.localizedDescription }
    }

    public func checkOrder(recoverPayment: Bool = false, silent: Bool = false) async {
        guard !isBusy, !isRefreshing, let order = currentOrder, let service = dependencies.service else { return }
        isBusy = true; defer { isBusy = false }
        do {
            let latest = order.merging(try await service.status(order: order.order))
            try await persist(latest)
            if latest.status == "paid" {
                if latest.redeemed != true { try await applyPaid(latest) }
                else if order.redeemed != true { await refreshAccess(forceCatalogRefresh: true) }
                return
            }
            // 待支付且缺少支付信息时补拉原订单，恢复旧订单后也能显示二维码。
            if recoverPayment, latest.status != "cancelled", !isOrderExpired(latest), latest.qrcode?.isEmpty != false, latest.qrImageURL?.isEmpty != false,
               latest.urlscheme?.isEmpty != false, await confirmPurchaseDevice() {
                let payment = try await service.retry(order: latest.order)
                try await persist(latest.merging(payment))
            }
        } catch is CancellationError { return }
        catch { if !silent { message = error.localizedDescription } }
    }

    /// 依次查询待处理订单状态，付款成功的尝试兑换。
    public func refreshPendingOrders(refreshAccessAfterwards: Bool = true) async {
        guard !isBusy, !isRefreshing, let service = dependencies.service else { return }
        beginReadFailureCollection()
        defer { endReadFailureCollection(discard: Task.isCancelled) }
        isBusy = true; defer { isBusy = false }
        var paidOrders: [OfficialSourceOrder] = []
        // 已从历史隐藏的订单仍可能是「保存了二维码但迟到付款」的订单；
        // 保留轮询，付款到达后由 merging 恢复显示并兑换。
        for order in orders where order.redeemed != true
            && (order.removedFromHistory == true
                || (order.status != "cancelled"
                    && !(order.status != "paid" && order.status != nil && isOrderExpired(order)))) {
            if order.status == "paid" {
                paidOrders.append(order)
                continue
            }
            do {
                let latest = order.merging(try await service.status(order: order.order))
                try await persist(latest, select: false)
                if latest.status == "paid", latest.redeemed != true { paidOrders.append(latest) }
            } catch is CancellationError { return }
            catch { reportReadFailure() }
        }
        for order in paidOrders {
            do { try await applyPaid(order) }
            catch { reportReadFailure() }
        }
        if refreshAccessAfterwards { await refreshEntitlement() }
    }

    /// Entry refreshes can fail on several independent read routes (plans,
    /// entitlement, catalog and pending orders). Coalesce them into one quiet page
    /// state; request diagnostics keep the underlying failure for investigation.
    private func beginReadFailureCollection() {
        if readFailureCollectionDepth == 0 {
            collectedReadFailure = false
            hasReadFailure = false
        }
        readFailureCollectionDepth += 1
    }

    private func endReadFailureCollection(discard: Bool) {
        if discard { collectedReadFailure = false }
        guard readFailureCollectionDepth > 0 else { return }
        readFailureCollectionDepth -= 1
        guard readFailureCollectionDepth == 0 else { return }
        hasReadFailure = collectedReadFailure
        collectedReadFailure = false
    }

    private func reportReadFailure() {
        if readFailureCollectionDepth > 0 {
            collectedReadFailure = true
        } else {
            hasReadFailure = true
        }
    }

    private var readingOrderDetails: Set<String> = []
    public func refreshOrderDetails(_ order: OfficialSourceOrder) async {
        guard order.redeemed == true, order.redeemedAt == nil,
              let service = dependencies.service,
              readingOrderDetails.insert(order.id).inserted else { return }
        defer { readingOrderDetails.remove(order.id) }
        do {
            let update = try await service.status(order: order.order)
            let latest = (orders.first { $0.id == order.id } ?? order).merging(update)
            try await persist(latest, select: false)
        } catch { /* 展开历史详情的补读失败不打断当前页面。 */ }
    }

    /// 取消只关闭待支付状态；迟到的真实付款仍以服务器确认为准。
    @discardableResult
    public func cancelOrder(_ order: OfficialSourceOrder) async -> Bool {
        // 用户发起取消时支付页停止轮询；等待正在完成的查单释放忙碌状态。
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while (isBusy || isRefreshing) && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return false }
        }
        if isBusy || isRefreshing {
            message = "订单查询尚未结束，请稍后再取消。"
            return false
        }
        guard !isBusy, !isRefreshing, order.redeemed != true, order.status != "paid",
              let service = dependencies.service else { return false }
        isBusy = true; defer { isBusy = false }
        do {
            let latest = order.merging(try await service.cancel(order: order.order))
            try await persist(latest)
            if latest.status == "paid" {
                try await applyPaid(latest)
                return false
            }
            return latest.status == "cancelled"
        } catch { message = error.localizedDescription; return false }
    }

    /// 仅删除本机未支付的历史记录，服务端保留对账记录，不删除授权。
    public func deleteOrder(_ order: OfficialSourceOrder) async {
        guard !isBusy, !isRefreshing, order.redeemed != true, order.status != "paid",
              order.status == "cancelled" || isOrderExpired(order),
              let store = dependencies.orderStore else { return }
        guard let service = dependencies.service, let device else {
            message = "无法确认订单状态，请连接网络并识别当前设备后重试。"
            return
        }
        isBusy = true; defer { isBusy = false }
        do {
            var latest = order
            var missingFromServer = false
            do {
                // 取消态也重新查一次，避免迟到的支付通知后误删已付款订单。
                let checked: OfficialSourceOrder
                if order.status == "cancelled" {
                    checked = try await service.status(order: order.order)
                } else {
                    checked = try await service.cancel(order: order.order)
                }
                latest = order.merging(checked)
            } catch let error as OfficialSourceError
                where error.code == "ORDER_NOT_FOUND" || error.code == "HTTP_404" {
                // 服务端已无此旧订单，可清除本机副本。
                missingFromServer = true
            } catch {
                message = "暂时无法核实订单是否付款，记录未删除；联网后重试。"
                return
            }
            if latest.status == "paid" {
                try await persist(latest)
                try await applyPaid(latest)
                return
            }
            guard latest.status == "cancelled" || isOrderExpired(latest) else {
                throw OfficialSourceError("暂时无法确认订单未付款，记录未删除；请稍后重试。")
            }
            if !missingFromServer {
                do {
                    try await service.hideOrder(order: latest.order, device: device)
                } catch let error as OfficialSourceError
                    where error.code == "ORDER_NOT_FOUND" || error.code == "HTTP_404" {
                    // 服务端无此记录时无需同步隐藏。
                    missingFromServer = true
                } catch let error as OfficialSourceError where error.code == "ORDER_ALREADY_PAID" {
                    if let confirmed = try? await service.status(order: order.order), confirmed.status == "paid" {
                        let paid = order.merging(confirmed)
                        try await persist(paid)
                        try await applyPaid(paid)
                    } else {
                        message = "服务器确认该订单已付款，不能删除。"
                    }
                    return
                } catch {
                    message = "服务器暂未确认删除，订单记录已保留；联网后重试。"
                    return
                }
            }
            // 保留最小对账记录，避免用户保存二维码后迟到付款却找不到原订单。
            // 界面隐藏此记录；后续验签到账时 merging 会恢复显示。
            var removed = latest
            removed.removedFromHistory = true
            let updated = orders.map { $0.id == order.id ? removed : $0 }
            try await store.save(updated)
            orders = updated
            if currentOrder?.id == order.id { currentOrder = nil }
        } catch { message = error.localizedDescription }
    }

    private func isOrderExpired(_ order: OfficialSourceOrder) -> Bool {
        guard let expires = orderExpiryTimestamp(order) else { return false }
        return Date().timeIntervalSince1970 >= Double(expires)
    }

    /// 旧订单可能没有 expiresAt；按创建时间加 5 分钟支付窗口兜底。
    private func orderExpiryTimestamp(_ order: OfficialSourceOrder) -> Int? {
        if let expires = order.expiresAt, expires > 0 { return expires }
        if let created = order.createdAt, created > 0 { return created + 300 }
        return nil
    }

    private func isFinished(_ order: OfficialSourceOrder) -> Bool {
        if order.redeemed == true { return true }
        if order.status == "paid" { return false }
        if order.status == "cancelled" { return true }
        return isOrderExpired(order)
    }

    private func applyPaid(_ order: OfficialSourceOrder) async throws {
        guard await confirmPurchaseDevice() else { throw OfficialSourceError("请先绑定设备或完成配对，再恢复授权。") }
        guard let device, let service = dependencies.service else {
            throw OfficialSourceError("订单已付款，请确认设备信息后再恢复授权。")
        }
        let result: OfficialSourceRedemption
        if let code = order.code, !code.isEmpty {
            result = try await service.redeem(code: code, device: device)
        } else if order.canRedeem == true {
            result = try await service.redeemOrder(order: order.order, device: device)
        } else {
            throw OfficialSourceError("此订单暂时无法恢复兑换，请刷新订单或联系管理员。")
        }
        guard result.ok else { throw OfficialSourceError(result.msg ?? "兑换未通过，请联系管理员。") }
        var redeemed = order
        redeemed.redeemed = true
        redeemed.redeemedAt = result.redeemedAt ?? redeemed.redeemedAt ?? Int(Date().timeIntervalSince1970)
        try await persist(redeemed)
        // 兑换响应已经是服务器确认的授权，立即显示；目录刷新不阻塞成功结果。
        if let expires = result.expires {
            await applyEntitlement(.init(ok: true, active: expires == 0 || Double(expires) > Date().timeIntervalSince1970,
                                         expires: expires))
        } else {
            await applyEntitlement(try await loadEntitlement())
        }
        refreshCatalogAfterRedemption(device: device)
    }

    private func refreshCatalogAfterRedemption(device: String) {
        let confirmedAccess = entitlement
        postPaymentCatalogTask?.cancel()
        let loadCatalog = dependencies.refreshCatalog
        postPaymentCatalogTask = Task { [weak self] in
            do {
                let next = try await loadCatalog(device)
                try Task.checkCancellation()
                guard let self, self.device == device, self.entitlement == confirmedAccess else { return }
                self.applyCatalog(next)
                self.catalogError = nil
            } catch is CancellationError { return }
            catch {
                guard let self, self.device == device, self.entitlement == confirmedAccess else { return }
                self.catalogError = error.localizedDescription
            }
        }
    }

    public func resetRedemptionResult() { redemptionResult = nil }

    public func clearCardStatus() { cardStatus = nil }

    private func applyEntitlement(_ next: OfficialSourceEntitlement?) async {
        entitlement = next
        isEntitlementStale = false
        if let device { dependencies.saveCachedEntitlement(device, next) }
        await dependencies.scheduleExpiryReminder(next)
    }

    public func redeem(_ code: String) async -> Bool {
        guard !isBusy, !isRefreshing else { return false }
        redemptionResult = nil
        cardStatus = nil
        message = nil
        isBusy = true; defer { isBusy = false }
        guard await confirmPurchaseDevice(), let device, let service = dependencies.service else {
            message = "请先绑定设备或完成配对，再兑换。"; return false
        }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 256 else { message = "请输入有效卡密。"; return false }
        do {
            let result: OfficialSourceRedemption
            do {
                result = try await service.redeem(code: trimmed, device: device)
            } catch let error where error is URLError
                || (error as? OfficialSourceError)?.code == "UNCONFIRMED_RESPONSE" {
                try Task.checkCancellation()
                // The server binds each voucher to a device once. Asking again
                // returns that binding and never grants an extra term on retry.
                result = try await service.redeem(code: trimmed, device: device)
            }
            try Task.checkCancellation()
            guard self.device == device else { return false }
            guard result.ok else { throw OfficialSourceError(result.msg ?? "卡密兑换失败，请检查后重试。") }
            redemptionResult = result
            if let expires = result.expires {
                // 兑换响应本身就是服务端确认的授权，先落状态；后续目录/授权刷新失败也不丢。
                await applyEntitlement(.init(
                    ok: true,
                    active: expires == 0 || Double(expires) > Date().timeIntervalSince1970,
                    expires: expires
                ))
            }
            if result.expires == nil, let access = try? await service.entitlement(device: device),
               self.device == device, access.ok, access.active {
                await applyEntitlement(access)
                redemptionResult = .init(ok: true, msg: result.msg, expires: access.expires, redeemedAt: result.redeemedAt)
            }
            if self.device == device, !Task.isCancelled {
                refreshCatalogAfterRedemption(device: device)
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            cardStatus = OfficialSourceCardStatusResolver.resolve(error)
            message = error.localizedDescription
            return false
        }
    }
}
