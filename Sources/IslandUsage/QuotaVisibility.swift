import Foundation

extension UsageReading {
    /// Project a snapshot for the live panel without rewriting the ledger or
    /// cached reading. Older Codex caches did not store the has_credits flag.
    func visibleQuota(at now: Date) -> UsageReading? {
        guard (validUntil ?? .distantFuture) > now else { return nil }
        var current = self
        current.windows.removeAll { window in
            if let reset = window.resetsAt { return reset <= now }
            guard provider == "claude", ["5h","7d"].contains(window.label) else { return false }
            return now.timeIntervalSince(window.observedAt ?? updatedAt) >= (window.label == "5h" ? 18000 : 604800)
        }
        if provider == "claude", windows.contains(where: { $0.label == "5h" }),
           !current.windows.contains(where: { $0.label == "5h" }) { current.observedFiveHour = true }
        current.resetCards = resetCards?.available(at: now)
        guard current.hasValue else { return nil }

        // Only an undated zero left on its own is ambiguous. A future reset,
        // valid card, explicit lifetime or real balance always takes priority.
        if provider == "codex", validUntil == nil,
           now.timeIntervalSince(updatedAt) >= 24 * 3600,
           current.windows.isEmpty, (current.resetCards?.count ?? 0) == 0,
           current.balances.allSatisfy({
               !$0.isCurrency && $0.unit == "credits" && $0.value == 0 && $0.limit == nil
           }) {
            return nil
        }
        return current
    }
}
