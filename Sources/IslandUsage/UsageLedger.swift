import Foundation

public enum UsagePeriod: String, CaseIterable, Codable, Sendable {
    case today, week, month, all

    var title: String {
        switch self {
        case .today: return uText("今天", "Today")
        case .week: return uText("7 天", "7 days")
        case .month: return uText("30 天", "30 days")
        case .all: return uText("全部", "All")
        }
    }

    func start(now: Date, calendar: Calendar) -> Date {
        if self == .all { return .distantPast }
        let count = self == .month ? 29 : self == .week ? 6 : 0
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -count, to: today) ?? today
    }
}

/// Token categories are disjoint. Cache and reasoning subtotals aren't charged twice.
public struct UsageTokens: Codable, Equatable, Sendable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var cacheLongWrite: Int
    public var reasoning: Int
    public var cache: Int { cacheRead + cacheWrite + cacheLongWrite }
    public var total: Int { input + output + cache + reasoning }

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0,
                cacheLongWrite: Int = 0, reasoning: Int = 0) {
        self.input = max(0, input)
        self.output = max(0, output)
        self.cacheRead = max(0, cacheRead)
        self.cacheWrite = max(0, cacheWrite)
        self.cacheLongWrite = max(0, cacheLongWrite)
        self.reasoning = max(0, reasoning)
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        .init(input: lhs.input + rhs.input, output: lhs.output + rhs.output, cacheRead: lhs.cacheRead + rhs.cacheRead,
              cacheWrite: lhs.cacheWrite + rhs.cacheWrite, cacheLongWrite: lhs.cacheLongWrite + rhs.cacheLongWrite,
              reasoning: lhs.reasoning + rhs.reasoning)
    }
    static func - (lhs: Self, rhs: Self) -> Self {
        .init(input: lhs.input - rhs.input, output: lhs.output - rhs.output, cacheRead: lhs.cacheRead - rhs.cacheRead,
              cacheWrite: lhs.cacheWrite - rhs.cacheWrite, cacheLongWrite: lhs.cacheLongWrite - rhs.cacheLongWrite,
              reasoning: lhs.reasoning - rhs.reasoning)
    }

    static func codex(_ data: [String: Any]) -> Self {
        func count(_ key: String) -> Int { ProviderDecoder.integer(data[key]) ?? 0 }
        let input = count("input_tokens")
        let output = count("output_tokens")
        let read = min(count("cached_input_tokens"), input)
        let write = min(count("cache_write_input_tokens"), input - read)
        let reason = min(count("reasoning_output_tokens"), output)
        return .init(input: input - read - write, output: output - reason, cacheRead: read, cacheWrite: write, reasoning: reason)
    }

    static func claude(_ data: [String: Any]) -> Self {
        func count(_ key: String) -> Int { ProviderDecoder.integer(data[key]) ?? 0 }
        let creation = data["cache_creation"] as? [String: Any]
        let long = ProviderDecoder.integer(creation?["ephemeral_1h_input_tokens"]) ?? 0
        let short = ProviderDecoder.integer(creation?["ephemeral_5m_input_tokens"]) ?? max(0, count("cache_creation_input_tokens") - long)
        return .init(input: count("input_tokens"), output: count("output_tokens"), cacheRead: count("cache_read_input_tokens"),
                     cacheWrite: short, cacheLongWrite: long)
    }
}

/// Standard USD / million tokens, snapshot 2026-12. Unknown models are not treated as free.
/// Sources: https://developers.openai.com/api/docs/pricing and https://platform.claude.com/docs/en/about-claude/pricing .
struct UsageRate {
    var input: Double
    var output: Double
    var cached: Double
    var write: Double
    var longWrite: Double

    init(_ input: Double, _ output: Double, _ cached: Double, _ write: Double? = nil, _ longWrite: Double? = nil) {
        self.input = input
        self.output = output
        self.cached = cached
        self.write = write ?? input
        self.longWrite = longWrite ?? input
    }

    static func lookup(model: String, tokens: UsageTokens) -> Self? {
        let m = model.lowercased().split(separator: "/").last.map(String.init) ?? ""
        let long = tokens.input + tokens.cache > 272_000
        func openAI(_ i: Double, _ o: Double, _ c: Double, explicit: Bool = true) -> Self {
            let base = long ? 2 * i : i
            return .init(base, long ? o * 1.5 : o, long ? c * 2 : c, explicit ? 1.25 * base : base, explicit ? 2.5 * base : base)
        }
        func claude(_ i: Double) -> Self { .init(i, i * 5, i * 0.1, i * 1.25, i * 2) }
        if m.hasPrefix("gpt-6.3-astra") || m.hasPrefix("gpt-6.2-astra") { return openAI(8, 40, 0.4) }
        if m.hasPrefix("gpt-6.2-sol") || m.hasPrefix("gpt-6.1-sol") { return openAI(2, 10, 0.1) }
        if m.hasPrefix("gpt-6.1-terra") { return openAI(1, 5, 0.05) }
        if m.hasPrefix("gpt-6-luna") { return openAI(0.10, 0.50, 0.01) }
        if m.hasPrefix("gpt-6-astra") { return openAI(8, 40, 0.8) }
        if m.hasPrefix("gpt-6-sol") { return openAI(2, 10, 0.2) }
        if m.hasPrefix("gpt-5.5-pro") { return openAI(30, 180, 30, explicit: false) }
        if m.hasPrefix("gpt-5.5") { return openAI(5, 30, 0.5, explicit: false) }
        if m.hasPrefix("gpt-5.4-mini") { return .init(0.75, 4.5, 0.075) }
        if m.hasPrefix("gpt-5.4-nano") { return .init(0.2, 1.25, 0.02) }
        if m.hasPrefix("gpt-5.4-pro") { return openAI(30, 180, 30, explicit: false) }
        if m.hasPrefix("gpt-5.4") { return openAI(2.5, 15, 0.25, explicit: false) }
        if m.hasPrefix("gpt-5.3-codex") || m.hasPrefix("gpt-5.2") { return .init(1.75, 14, 0.175) }
        if m.hasPrefix("gpt-5-mini") || m.hasPrefix("gpt-5.1-codex-mini") { return .init(0.25, 2, 0.025) }
        if m.hasPrefix("gpt-5.1") || m == "gpt-5" || m.hasPrefix("gpt-5-codex") { return .init(1.25, 10, 0.125) }
        if m.hasPrefix("gpt-4.1-mini") { return .init(0.4, 1.6, 0.1) }
        if m.hasPrefix("gpt-4.1") { return .init(2, 8, 0.5) }
        if m.hasPrefix("gpt-4o-mini") { return .init(0.15, 0.6, 0.075) }
        if m.hasPrefix("gpt-4o") { return .init(2.5, 10, 1.25) }
        if m.contains("claude") {
            let name = m.replacingOccurrences(of: ".", with: "-")
            if name.contains("opus-5-5") { return claude(8) }
            if name.contains("fable-5") || name.contains("mythos-5") { return claude(10) }
            if name.contains("opus-4-1") || name.contains("opus-4-2025") || name.contains("claude-3-opus") { return claude(15) }
            if name.contains("opus-4") { return claude(5) }
            if name.contains("sonnet-4") || name.contains("3-5-sonnet") || name.contains("3-7-sonnet") { return claude(3) }
            if name.contains("haiku-4") { return claude(1) }
            if name.contains("3-5-haiku") { return claude(0.8) }
        }
        return nil
    }

    func charge(_ tokens: UsageTokens) -> Double {
        (Double(tokens.input) * input + Double(tokens.output + tokens.reasoning) * output
         + Double(tokens.cacheRead) * cached + Double(tokens.cacheWrite) * write
         + Double(tokens.cacheLongWrite) * longWrite) / 1_000_000
    }
}

public struct UsageBucket: Codable, Equatable, Sendable {
    public var provider: String
    public var account: String
    public var model: String
    public var session: String
    public var date: Date
    public var tokens: UsageTokens
    public var messages: Int
    public var skills: [String: Int]
    public var estimatedCost: Double
    public var pricedTokens: Int

    public init(provider: String, account: String = "", model: String, session: String, date: Date,
                tokens: UsageTokens = .init(), messages: Int = 0, skills: [String: Int] = [:], actualCost: Double? = nil) {
        self.provider = provider
        self.account = account
        self.model = model
        self.session = session
        self.date = date
        self.tokens = tokens
        self.messages = messages
        self.skills = skills
        let cost = actualCost ?? UsageRate.lookup(model: model, tokens: tokens)?.charge(tokens)
        estimatedCost = cost ?? 0
        pricedTokens = cost == nil ? 0 : tokens.total
    }

    mutating func merge(_ next: UsageBucket) {
        tokens = tokens + next.tokens
        messages += next.messages
        for (name, count) in next.skills { skills[name, default: 0] += count }
        estimatedCost += next.estimatedCost
        pricedTokens += next.pricedTokens
    }
}

public struct UsageTotals: Equatable, Sendable {
    public var tokens = UsageTokens()
    public var messages = 0
    public var estimatedCost: Double = 0
    public var pricedTokens = 0
    public var hasPartialCost: Bool { pricedTokens < tokens.total && pricedTokens > 0 }
    public var sessionCount: Int { seen.count }
    private var seen: Set<String> = []
    mutating func add(_ bucket: UsageBucket) {
        tokens = tokens + bucket.tokens
        messages += bucket.messages
        estimatedCost += bucket.estimatedCost
        pricedTokens += bucket.pricedTokens
        seen.insert(bucket.provider + ":" + bucket.session)
    }
}

public struct UsageBreakdown: Sendable {
    struct Account: Sendable {
        let provider: String
        let account: String
    }
    public struct Model: Hashable, Sendable {
        public let provider: String
        public let name: String
    }
    public private(set) var total = UsageTotals()
    public private(set) var activity: [Date: UsageTotals] = [:]
    public private(set) var trend: [Date: UsageTotals] = [:]
    public private(set) var models: [Model: UsageTotals] = [:]
    public private(set) var skills: [String: Int] = [:]
    private(set) var accounts: [String: Account] = [:]

    func unlinkedHistory(for accountID: String) -> String? {
        guard let separator = accountID.firstIndex(of: ":") else { return nil }
        let id = UsageReading.id(String(accountID[..<separator]), "")
        return accountID != id && accounts[id] != nil ? id : nil
    }

    public init(buckets: [UsageBucket], period: UsagePeriod, accountID: String? = nil,
                now: Date = Date(), calendar: Calendar = .current) {
        let start = period.start(now: now, calendar: calendar)
        let month = calendar.dateInterval(of: .month, for: now)?.start ?? now
        let end = calendar.dateInterval(of: .day, for: now)?.end ?? now
        var earliest = month
        for bucket in buckets {
            let account = UsageReading.id(bucket.provider, bucket.account)
            if accounts[account] == nil {
                accounts[account] = Account(provider: bucket.provider, account: bucket.account)
            }
            guard bucket.date < end else { continue }
            if let accountID, accountID != account, accountID != bucket.provider { continue }
            let day = calendar.startOfDay(for: bucket.date)
            activity[day, default: .init()].add(bucket)
            if bucket.date < start { continue }
            total.add(bucket)
            models[Model(provider: bucket.provider, name: bucket.model), default: .init()].add(bucket)
            for (key, value) in bucket.skills { skills[key, default: 0] += value }
            let key: Date
            switch period {
            case .today: key = calendar.dateInterval(of: .hour, for: bucket.date)?.start ?? bucket.date
            case .week, .month: key = day
            case .all: key = calendar.dateInterval(of: .month, for: day)?.start ?? day
            }
            earliest = min(earliest, key)
            trend[key, default: .init()].add(bucket)
        }

        let unit: Calendar.Component = period == .today ? .hour : (period == .all ? .month : .day)
        var date = period == .all ? earliest : start
        let last = period == .today ? (calendar.dateInterval(of: .day, for: now)?.end.addingTimeInterval(-1) ?? now) : now
        for _ in 0..<1200 {
            guard date <= last else { break }
            if trend[date] == nil { trend[date] = UsageTotals() }
            guard let next = calendar.date(byAdding: unit, value: 1, to: date) else { break }
            date = next
        }
    }
}
