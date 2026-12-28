import Foundation
import IslandCore

@inline(__always)
func uText(_ chinese: String, _ english: String) -> String {
    IslandText.t(chinese, english)
}

public enum UsageMenuStyle: String, Codable, CaseIterable, Sendable {
    case single, countdown, pair, stacked

    public var title: String {
        switch self {
        case .single: return uText("最紧的额度", "Tightest limit")
        case .countdown: return uText("最紧的额度 + 剩多久", "Tightest limit + reset time")
        case .pair: return uText("两个额度，左右并排", "Two limits side by side")
        case .stacked: return uText("两个额度，上下叠放", "Two limits stacked")
        }
    }
}

public struct UsageAmount: Codable, Hashable, Sendable {
    public var value: Decimal
    public var limit: Decimal?
    public var unit: String
    public var isCurrency: Bool

    public init(value: Decimal, limit: Decimal? = nil, unit: String, isCurrency: Bool = false) {
        self.value = value
        self.limit = limit
        self.unit = unit
        self.isCurrency = isCurrency
    }

    public func display(_ amount: Decimal? = nil, compact: Bool = false) -> String {
        let value = amount ?? self.value
        if compact && abs(value) >= 10_000 {
            let amount = UsageFormat.short(NSDecimalNumber(decimal: value).doubleValue)
            if isCurrency && unit == "USD" { return "$" + amount }
            if isCurrency && unit == "CNY" { return "¥" + amount }
            return amount + " " + unit
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = isCurrency ? .currency : .decimal
        formatter.minimumFractionDigits = isCurrency ? 2 : 0
        formatter.maximumFractionDigits = compact ? 2 : 8
        if isCurrency {
            formatter.currencyCode = unit
            if unit == "CNY" { formatter.currencySymbol = "¥" }
        }
        let result = formatter.string(from: NSDecimalNumber(decimal: value)) ?? "\(value)"
        return isCurrency ? result : result + " " + unit
    }
}

public struct UsageWindow: Hashable, Codable, Sendable {
    public var label: String
    public var usedPercent: Double
    public var observedAt: Date? = nil
    public var resetsAt: Date?
    public var durationMinutes: Int?
    public var amount: UsageAmount?

    public init(label: String, usedPercent: Double, resetsAt: Date? = nil, durationMinutes: Int? = nil, amount: UsageAmount? = nil) {
        self.label = label
        self.usedPercent = usedPercent.isFinite ? min(100, max(0, usedPercent)) : 0
        self.resetsAt = resetsAt
        self.durationMinutes = durationMinutes ?? Self.minutes(for: label)
        self.amount = amount
    }

    static func minutes(for label: String) -> Int? {
        let s = label.lowercased()
        if s == "monthly" || s == "month" || s == "月" { return 43_200 }
        if s == "weekly" || s == "week" || s == "周" { return 10_080 }
        let factors = ["min": 1, "m": 1, "h": 60, "d": 1440, "w": 10080, "mo": 43200]
        guard let factor = factors[String(s.drop(while: { $0.isNumber }))],
              let count = Int(s.prefix(while: { $0.isNumber })), (1...100_000).contains(count) else { return nil }
        return count * factor
    }

    static func shortLabel(minutes: Int) -> String {
        if minutes == 43_200 { return "1mo" }
        if minutes > 0 && minutes % 1440 == 0 { return "\(minutes / 1440)d" }
        if minutes > 0 && minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }

    var fullLabel: String {
        switch label.lowercased() {
        case "5h": return uText("5 小时会话", "5-hour session")
        case "7d": return uText("7 天周限额", "Weekly limit")
        case "1mo": return uText("月度额度", "Monthly limit")
        default: return label
        }
    }

    public func percent(remaining: Bool) -> Int { Int((remaining ? 100 - usedPercent : usedPercent).rounded()) }

    public func countdown(now: Date = Date()) -> String? {
        resetsAt.map { UsageFormat.interval($0.timeIntervalSince(now)) }
    }
}

public struct UsageResetCards: Codable, Hashable, Sendable {
    public var count: Int
    public var earliestExpiry: Date?
    private var expirationDates: [Date]?

    public init(count: Int, earliestExpiry: Date? = nil) {
        self.count = max(0, count)
        self.earliestExpiry = earliestExpiry
    }

    init(count: Int, expirationDates: [Date]) {
        self.init(count: count, earliestExpiry: expirationDates.min())
        if count > 1 && expirationDates.count == count { self.expirationDates = expirationDates.sorted() }
    }

    /// Only a complete set of expiry times can establish how many cards remain.
    /// For an aggregate with an elapsed first expiry, wait for a fresh count.
    func available(at now: Date) -> Self? {
        guard let earliestExpiry, earliestExpiry <= now else { return self }
        guard count > 1 else { return Self(count: 0) }
        guard let expirationDates, expirationDates.count == count else { return nil }
        let remaining = expirationDates.filter { $0 > now }
        return Self(count: remaining.count, expirationDates: remaining)
    }
}

public struct UsageReading: Identifiable, Codable, Hashable, Sendable {
    public var provider: String
    public var name: String
    public var account: String
    public var plan: String
    public var windows: [UsageWindow]
    public var balances: [UsageAmount]
    public var resetCards: UsageResetCards?
    public var updatedAt: Date
    public var validUntil: Date?
    /// A local origin label, never an account ID or a path.
    public var origin: String? = nil
    var desktopReference: String? = nil
    var observedFiveHour: Bool? = nil
    var needsFiveHourReading: Bool {
        guard provider == "claude", !windows.contains(where: { $0.label == "5h" }) else { return false }
        let tier = plan.lowercased().split(whereSeparator: { !$0.isLetter }).first
        return observedFiveHour == true || tier == "pro" || tier == "max"
    }
    public var id: String { Self.id(provider, account) }
    static func id(_ provider: String, _ account: String) -> String { provider + ":" + account }

    public init(provider: String, name: String = "", account: String = "", plan: String = "",
                windows: [UsageWindow] = [], balances: [UsageAmount] = [], resetCards: UsageResetCards? = nil,
                updatedAt: Date = Date(), validUntil: Date? = nil) {
        self.provider = provider
        self.name = name.isEmpty ? UsageFormat.provider(provider) : name
        self.account = account
        self.plan = plan
        self.windows = windows
        self.balances = balances
        self.resetCards = resetCards
        self.updatedAt = updatedAt
        self.validUntil = validUntil
    }

    public var balance: UsageAmount? { balances.first { $0.value > 0 } ?? balances.first }
    public var isCurrent: Bool { validUntil.map { $0 > Date() } ?? true }
    public var hasValue: Bool { !windows.isEmpty || !balances.isEmpty || (resetCards?.count ?? 0) > 0 }
    public var tightest: UsageWindow? { windows.max { $0.usedPercent < $1.usedPercent } }

    public func summary(remaining: Bool = false, style: UsageMenuStyle = .pair, now: Date = Date()) -> String {
        guard let tightest else { return balance?.display(compact: true) ?? "—" }
        switch style {
        case .single, .countdown:
            let suffix = style == .countdown ? tightest.countdown(now: now).map { " " + $0 } ?? "" : ""
            return "\(tightest.percent(remaining: remaining))%" + suffix
        case .pair, .stacked:
            return windows.prefix(2).map { "\($0.percent(remaining: remaining))%" }
                .joined(separator: style == .stacked ? "\n" : " · ")
        }
    }
}

public struct UsageAlert: Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case warning, exhausted, restored, lowBalance, cardsAdded, cardsExpiring
    }
    public var id: UUID = UUID()
    public var title: String
    public var message: String
    public var provider: String
    public var account: String
    public var kind: Kind
    public var percent: Double?
    public var expiresAt: Date?
    public var windowLabel: String?
    /// Number added for cardsAdded, total currently available for cardsExpiring.
    public var cardCount: Int?

    public init(title: String, message: String, provider: String, account: String = "",
                kind: Kind, percent: Double? = nil, expiresAt: Date? = nil,
                windowLabel: String? = nil, cardCount: Int? = nil) {
        self.title = title
        self.message = message
        self.provider = provider
        self.account = account
        self.kind = kind
        self.percent = percent
        self.expiresAt = expiresAt
        self.windowLabel = windowLabel
        self.cardCount = cardCount
    }
}

public enum UsageFormat {
    public static func provider(_ name: String) -> String {
        switch name.lowercased() {
        case "codex": return "Codex"
        case "claude": return "Claude Code"
        case "gemini": return "Gemini CLI"
        case "agy", "antigravity": return "Antigravity"
        case "cursor": return "Cursor"
        case "opencode": return "OpenCode"
        case "dsh": return "DeepSeek Harness"
        case "deepseek": return "DeepSeek"
        case "zcode": return "ZCode"
        case "glm": return "GLM"
        case "minimax": return "MiniMax"
        case "pi": return "Pi"
        case "ohmypi": return "Oh My Pi"
        case "grok": return "Grok Build"
        case "kimi": return "Kimi Code"
        default: return name.prefix(1).uppercased() + name.dropFirst()
        }
    }

    static func short(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        for (factor, unit) in [(1e12, "T"), (1e9, "B"), (1e6, "M"), (1e3, "K")] where abs(value) >= factor {
            let scaled = value / factor
            var result = String(format: abs(scaled) < 10 ? "%.2f" : "%.1f", scaled)
            while result.hasSuffix("0") { result.removeLast() }
            if result.hasSuffix(".") { result.removeLast() }
            return result + unit
        }
        return String(format: "%.0f", value)
    }

    static func usd(_ value: Double) -> String {
        if value > 0 && value < 0.01 { return "<$0.01" }
        if value > 999_999 { return "$" + short(value) }
        return String(format: "$%.2f", value)
    }

    public static func interval(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0m" }
        let minutes = Int(ceil(min(seconds, 315_360_000) / 60))
        let hours = minutes / 60
        if hours >= 24 { return "\(hours / 24)d" + (hours % 24 > 0 ? "\(hours % 24)h" : "") }
        if hours > 0 { return "\(hours)h" + (minutes % 60 > 0 ? "\(minutes % 60)m" : "") }
        return "\(minutes)m"
    }

    static func time(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return uText("无重置时间", "No reset time") }
        let time = date.formatted(date: .omitted, time: .shortened)
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return uText("明天 ", "Tomorrow ") + time
        }
        return date.formatted(.dateTime.month().day().hour().minute())
    }
}
