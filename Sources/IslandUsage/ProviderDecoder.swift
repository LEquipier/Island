import Foundation

/// Quota snapshots only. Missing percentages, timestamps and card counts stay missing.
enum ProviderDecoder {
    typealias Object = [String: Any]

    static func codex(_ raw: Object, account: String, now: Date) -> UsageReading? {
        let object = (raw["rate_limits"] ?? raw["rateLimits"]) as? Object ?? raw
        let key = (object["limit_id"] ?? object["limitId"]) as? String ?? "codex"
        var windows: [UsageWindow] = []
        for (field, fallback) in [("primary", "1"), ("secondary", "2")] {
            guard let window = object[field] as? Object, let used = number(window["used_percent"] ?? window["usedPercent"]) else { continue }
            let minutes = integer(window["window_minutes"] ?? window["windowDurationMins"] ?? window["window_duration_mins"])
            let label = minutes.map(UsageWindow.shortLabel(minutes:)) ?? fallback
            let date = Dates.decode(window["resets_at"] ?? window["resetsAt"])
            windows.append(.init(label: label, usedPercent: used, resetsAt: date, durationMinutes: minutes))
        }
        var balances: [UsageAmount] = []
        if let credits = object["credits"] as? Object,
           (credits["unlimited"] as? Bool) != true, let amount = decimal(credits["balance"]) {
            // Codex can send a zero placeholder for plans without a credit wallet.
            // An explicit or legacy wallet reporting an actual zero is still useful.
            let hasCredits = (credits["has_credits"] ?? credits["hasCredits"]) as? Bool
            if hasCredits != false || amount != 0 {
                balances.append(.init(value: amount, unit: "credits"))
            }
        }
        let resetCards = cards(raw) ?? cards(object)
        guard !windows.isEmpty || !balances.isEmpty || (resetCards?.count ?? 0) > 0 else { return nil }
        let label = ["codex", "default", ""].contains(key) ? account : [account, key].filter { !$0.isEmpty }.joined(separator: " · ")
        return .init(provider: "codex", account: label, plan: (object["plan_type"] ?? object["planType"]) as? String ?? "",
                     windows: windows, balances: balances, resetCards: resetCards, updatedAt: now)
    }

    static func claude(_ raw: Object, account: String, now: Date) -> UsageReading? {
        let object = (raw["rate_limits"] ?? raw["rateLimits"]) as? Object ?? raw
        var windows: [UsageWindow] = []
        for (field, label) in [("five_hour", "5h"), ("seven_day", "7d"), ("seven_day_opus", "Opus"),
                               ("seven_day_sonnet", "Sonnet"), ("seven_day_oauth_apps", "OAuth")] {
            guard let window = object[field] as? Object,
                  let used = number(window["used_percentage"] ?? window["used_percent"] ?? window["utilization"]) else { continue }
            let date = Dates.decode(window["resets_at"] ?? window["resetsAt"])
            windows.append(.init(label: label, usedPercent: used, resetsAt: date, durationMinutes: field == "five_hour" ? 300 : 10_080))
        }
        if let spend = object["spend_limit"] as? Object, let used = number(spend["used_percentage"]) {
            var amount: UsageAmount?
            if let dollars = decimal(spend["used_usd"]) {
                amount = .init(value: dollars, limit: decimal(spend["limit_usd"]), unit: "USD", isCurrency: true)
            }
            let label = spend["period"] as? String ?? "Spend"
            windows.append(.init(label: label, usedPercent: used, resetsAt: Dates.decode(spend["resets_at"]), amount: amount))
        }
        if let extra = object["extra_usage"] as? Object, extra["is_enabled"] as? Bool == true,
           let used = decimal(extra["used_credits"]), let total = decimal(extra["monthly_limit"]), total > 0 {
            let amount = UsageAmount(value: used / 100, limit: total / 100, unit: "USD", isCurrency: true)
            windows.append(.init(label: "Extra", usedPercent: NSDecimalNumber(decimal: used / total * 100).doubleValue,
                                 resetsAt: Dates.decode(extra["resets_at"]), durationMinutes: 43_200, amount: amount))
        }
        guard !windows.isEmpty || cards(object) != nil else { return nil }
        return .init(provider: "claude", account: account, plan: object["plan"] as? String ?? "",
                     windows: windows, resetCards: cards(object), updatedAt: now)
    }

    static func cards(_ object: Object) -> UsageResetCards? {
        if let raw = (object["rateLimitResetCredits"] ?? object["rate_limit_reset_credits"]) as? Object,
           let count = integer(raw["availableCount"] ?? raw["available_count"]) {
            let entries = raw["credits"] as? [Object] ?? []
            let expires = entries.filter { ($0["status"] as? String ?? "available") == "available" }
                .compactMap { Dates.decode($0["expiresAt"] ?? $0["expires_at"]) }
            return .init(count: count, expirationDates: expires)
        }
        if let raw = (object["reset_cards"] ?? object["resetCards"] ?? object["reset_credits"] ?? object["resetCredits"]) as? Object,
           let count = integer(raw["count"] ?? raw["available"] ?? raw["remaining"]) {
            return .init(count: count, earliestExpiry: Dates.decode(raw["expires_at"] ?? raw["expiresAt"] ?? raw["earliestExpiry"]))
        }
        if let entries = (object["reset_cards"] ?? object["resetCards"]) as? [Object] {
            let available = entries.filter { ($0["status"] as? String ?? "available") == "available" }
            return .init(count: available.count, expirationDates: available.compactMap { Dates.decode($0["expires_at"] ?? $0["expiresAt"]) })
        }
        return nil
    }

    static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    static func integer(_ value: Any?) -> Int? {
        guard let n = number(value), n >= 0, n <= 1e12 else { return nil }
        return Int(n)
    }

    static func decimal(_ value: Any?) -> Decimal? {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
            return n.decimalValue
        }
        if let text = value as? String, text.count <= 64,
           text.range(of: #"^-?\d+(?:\.\d+)?\z"#, options: .regularExpression) != nil {
            return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
        }
        return nil
    }
}
