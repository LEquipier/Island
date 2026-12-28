import Foundation

public enum CodexCreditDisplay: String, Codable, Sendable {
    case credits, estimatedUSD

    // A display estimate only. The stored balance and alert thresholds remain in credits.
    static let creditsPerDollar: Decimal = 25
}

extension UsagePreferences {
    func displayBalance(_ amount: UsageAmount, provider: String, value: Decimal? = nil, compact: Bool = false) -> String {
        guard provider == "codex", codexCreditDisplay == .estimatedUSD,
              !amount.isCurrency, amount.unit.lowercased() == "credits" else {
            return amount.display(value, compact: compact)
        }
        let dollars = (value ?? amount.value) / CodexCreditDisplay.creditsPerDollar
        let usd = UsageAmount(value: dollars, unit: "USD", isCurrency: true)
        if dollars > 0, dollars < 0.01 { return "<$0.01" }
        return "≈" + usd.display(compact: compact)
    }
}

extension UsageCenter {
    func sourceTitle(_ source: UsageSource) -> String {
        guard source.kind == .deepseek else { return source.name }
        let label = accountTitle(provider: source.id, account: "")
        return label.isEmpty || label == source.name ? source.name : source.name + " · " + label
    }

    /// Menu-bar text follows the same source and unit choices as the island.
    public func summary(for reading: UsageReading) -> String {
        let style = preferences.sources.first { $0.id == reading.provider }?.display ?? .auto
        if style == .value || style == .total || (style == .auto && reading.windows.isEmpty) {
            guard let amount = reading.balance else { return "—" }
            let value = preferences.displayBalance(amount, provider: reading.provider, compact: true)
            guard style == .total, let limit = amount.limit else { return value }
            return value + " / " + preferences.displayBalance(amount, provider: reading.provider, value: limit, compact: true)
        }
        guard !reading.windows.isEmpty else { return "—" }
        return reading.summary(remaining: preferences.remaining, style: preferences.menuBarStyle)
    }

    func refreshError(for reading: UsageReading) -> String? {
        if let problem = lastError[reading.provider] { return problem.description }
        guard reading.provider == "codex", let last = codexSnapshot?.reading,
              last.id == reading.id, last.updatedAt >= reading.updatedAt else { return nil }
        return codexRefreshError
    }

    func lastKnownHint(for reading: UsageReading) -> String? {
        let reason = refreshError(for: reading)
        guard reason != nil || reading.isHistorical(at: Date()) else { return nil }
        let rows = reading.windows.compactMap { window -> String? in
            guard let time = window.observedAt else { return nil }
            return window.fullLabel + " · " + time.formatted(date: .abbreviated, time: .shortened)
        }
        let fallback = uText("上次更新", "Last updated") + " " + reading.updatedAt.formatted(date: .abbreviated, time: .shortened)
        return ([reason, reading.observedSource].compactMap { $0 } + (rows.isEmpty ? [fallback] : rows))
            .joined(separator: "\n")
    }
}
