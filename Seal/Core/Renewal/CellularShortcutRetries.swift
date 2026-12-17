/// Only consecutive stalls consume retries. Successful work replenishes the budget.
struct CellularShortcutRetries {
    private var token: String?
    private var remaining = 3

    init(token: String? = nil) {
        self.token = token
    }

    mutating func allowRetry(token: String) -> Bool {
        // A restored workflow can enter without running Begin in this process.
        if self.token == nil { self.token = token }
        guard self.token == token, remaining > 0 else { return false }
        remaining -= 1
        return true
    }

    mutating func reset(token: String) {
        guard self.token == token else { return }
        self = Self(token: token)
    }
}
