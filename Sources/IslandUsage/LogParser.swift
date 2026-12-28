import Foundation
import CryptoKit
import Darwin

func localID(_ value: String, count: Int = 12) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var bytes = [UInt8]()
    bytes.reserveCapacity(count * 2)
    for byte in SHA256.hash(data: Data(value.utf8)).prefix(count) {
        bytes.append(digits[Int(byte >> 4)])
        bytes.append(digits[Int(byte & 15)])
    }
    return String(decoding: bytes, as: UTF8.self)
}

/// Per-log aggregate, compact enough to retain between scans.
/// Never contains message bodies, tool arguments, raw account IDs, session paths or credentials.
struct LogCursor: Codable {
    typealias Object = [String: Any]
    var provider: String
    var account: String
    var session: String
    var inode: UInt64 = 0
    var offset: UInt64 = 0
    var size: UInt64 = 0
    var modified: Date = .distantPast
    var model = ""
    var rows: [String: UsageBucket] = [:]
    var readings: [String: UsageReading] = [:]
    var usesDetailedCodex = false
    var lastTotal: UsageTokens?
    var recentResponses: [String] = []
    var lastClaude: LastClaude?
    var lastTaskDate: Date?
    var taskHasUserMessage = false
    var completedInput = false

    struct LastClaude: Codable {
        var id: String
        var key: String
        var tokens: UsageTokens
        var skills: Set<String>
    }

    init(provider: String, account: String = "", session: String) {
        self.provider = provider
        self.account = account
        self.session = session
    }

    func matches(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let head = bytes.baseAddress else { return false }
        let count = min(640, bytes.count)
        @inline(__always) func contains(_ field: StaticString) -> Bool {
            memmem(head, count, field.utf8Start, field.utf8CodeUnitCount) != nil
        }
        switch provider {
        case "codex":
            // Match complete event names so large item_completed records containing
            // content_token_count or function_call_output are never fully decoded.
            if contains("\"response_item\"") {
                return contains("\"function_call\"") && (contains("\"skill\"") || contains("\"use_skill\"") || contains("\"load_skill\""))
            }
            if contains("\"event_msg\"") {
                return contains("\"token_count\"") || contains("\"task_started\"") || contains("\"user_message\"") ||
                       contains("\"skill_used\"") || contains("\"skill_invoked\"")
            }
            return contains("\"token_usage_record\"") || contains("\"turn_context\"") || contains("\"session_meta\"")
        case "claude": return contains("\"assistant\"") || contains("\"user\"") || contains("\"rate_limits\"")
        case "dsh": return contains("\"request/context\"") || contains("\"model/selection\"") ||
                           contains("\"assistant/message\"") || contains("\"user/message\"")
        default: return true
        }
    }

    mutating func parse(line: Data.SubSequence, fallbackDate: Date, matched: Bool = false) {
        guard !line.isEmpty, line.count < 4_194_304, matched || line.withUnsafeBytes({ matches($0) }) else { return }
        guard let raw = try? JSONSerialization.jsonObject(with: line) as? Object else { return }
        let date = Dates.decode(raw["timestamp"] ?? raw["time"]) ?? fallbackDate
        switch provider {
        case "codex": parseCodex(raw, at: date)
        case "claude": parseClaude(raw, at: date)
        case "dsh": parseDSH(raw, at: date)
        case "gemini": parseGemini(raw, at: date)
        default: parseGeneric(raw, at: date)
        }
    }

    mutating func parseCodex(_ raw: Object, at date: Date) {
        guard let type = raw["type"] as? String, let p = raw["payload"] as? Object else { return }
        switch type {
        case "session_meta":
            if let id = p["id"] as? String, localID(id) != session, !rows.isEmpty { return }
            if let value = p["creator_account_id"] as? String, !value.isEmpty {
                account = "ID · " + localID(value, count: 4)
            }
            if let m = cleanLabel(p["model"]) { model = m }
        case "turn_context":
            if let m = cleanLabel(p["model"]) { model = m }
        case "token_usage_record":
            usesDetailedCodex = true
            // Forked Codex transcripts can contain copies of parent turns.
            if let thread = p["thread_id"] as? String, !thread.isEmpty, localID(thread) != session { return }
            guard let usage = p["usage"] as? Object else { return }
            if let id = p["response_id"] as? String, !id.isEmpty {
                let key = localID(id)
                guard !recentResponses.contains(key) else { return }
                recentResponses.append(key)
                if recentResponses.count > 32 { recentResponses.removeFirst() }
            }
            if let m = cleanLabel(p["model"]) { model = m }
            record(at: date, tokens: .codex(usage))
        case "event_msg":
            switch p["type"] as? String {
            case "task_started":
                lastTaskDate = date
                taskHasUserMessage = false
                record(at: date, messages: 1)
            case "user_message":
                if lastTaskDate == nil || taskHasUserMessage { record(at: date, messages: 1) }
                taskHasUserMessage = true
            case "skill_invoked", "skill_used":
                if let name = cleanSkill(p["name"] ?? p["skill"]) { record(at: date, skills: [name: 1]) }
            case "token_count":
                if (p["rate_limits"] ?? p["rateLimits"]) is Object,
                   let reading = ProviderDecoder.codex(p, account: account, now: date) {
                    remember(reading)
                }
                guard !usesDetailedCodex, let info = p["info"] as? Object else { return }
                let latest = (info["last_token_usage"] as? Object).map(UsageTokens.codex)
                if let cumulative = info["total_token_usage"] as? Object {
                    let total = UsageTokens.codex(cumulative)
                    defer { lastTotal = total }
                    if let previous = lastTotal, previous.total == total.total { return }
                    let delta = lastTotal.map { total - $0 } ?? total
                    let usage = lastTotal == nil || total.total < (lastTotal?.total ?? 0) ? (latest ?? delta) : delta
                    record(at: date, tokens: usage)
                } else if let latest { record(at: date, tokens: latest) }
            default: break
            }
        case "response_item":
            if p["type"] as? String == "function_call", let name = p["name"] as? String,
               ["skill", "use_skill", "load_skill"].contains(name.lowercased()), let arguments = p["arguments"] as? String,
               arguments.utf8.count < 8192, let input = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? Object,
               let skill = cleanSkill(input["name"] ?? input["skill"]) {
                record(at: date, skills: [skill: 1])
            }
        default: break
        }
    }

    mutating func parseClaude(_ raw: Object, at date: Date) {
        if let reading = ProviderDecoder.claude(raw, account: account, now: date) { remember(reading) }
        guard let msg = raw["message"] as? Object else { return }
        let content = msg["content"] as? [Object] ?? []
        switch raw["type"] as? String {
        case "user":
            if raw["isMeta"] as? Bool != true, raw["toolUseResult"] == nil,
               !content.contains(where: { $0["type"] as? String == "tool_result" }) { record(at: date, messages: 1) }
        case "assistant":
            guard let usage = msg["usage"] as? Object, msg["model"] as? String != "<synthetic>" else { return }
            if let m = cleanLabel(msg["model"]) { model = m }
            let tokens = UsageTokens.claude(usage)
            var names: Set<String> = []
            for item in content where item["type"] as? String == "tool_use" && item["name"] as? String == "Skill" {
                if let input = item["input"] as? Object, let name = cleanSkill(input["skill"]) { names.insert(name) }
            }
            let id = (msg["id"] ?? raw["requestId"]) as? String
            var allNames = names
            // Streaming chunks share an assistant id and repeat the full token usage.
            if let id, let previous = lastClaude, previous.id == localID(id), var row = rows[previous.key] {
                names.subtract(previous.skills)
                allNames.formUnion(previous.skills)
                let old = UsageBucket(provider: provider, model: row.model, session: session, date: date, tokens: previous.tokens)
                row.tokens = row.tokens - previous.tokens
                row.estimatedCost = max(0, row.estimatedCost - old.estimatedCost)
                row.pricedTokens = max(0, row.pricedTokens - old.pricedTokens)
                rows[previous.key] = row
            }
            let key = record(at: date, tokens: tokens, skills: Dictionary(uniqueKeysWithValues: names.map { ($0, 1) }))
            lastClaude = id.map { LastClaude(id: localID($0), key: key, tokens: tokens, skills: allNames) }
        default: break
        }
    }

    mutating func parseDSH(_ raw: Object, at date: Date) {
        guard let details = raw["data"] as? Object else { return }
        switch raw["type"] as? String {
        case "request/context", "model/selection":
            if let m = cleanLabel(details["model"]) { model = m }
        case "user/message": record(at: date, messages: 1)
        case "assistant/message":
            guard let usage = details["usage"] as? Object else { return }
            let input = ProviderDecoder.integer(usage["inputTokens"]) ?? 0
            let output = ProviderDecoder.integer(usage["outputTokens"]) ?? 0
            let cache = min(input, ProviderDecoder.integer(usage["cachedInputTokens"]) ?? 0)
            record(at: date, tokens: .init(input: input - cache, output: output, cacheRead: cache))
        default: break
        }
    }

    mutating func parseGemini(_ raw: Object, at date: Date) {
        let msg = raw["message"] as? Object ?? raw
        if msg["type"] as? String == "user" { record(at: date, messages: 1) }
        guard let usage = msg["tokens"] as? Object else { return }
        if let m = cleanLabel(msg["model"]) { model = m }
        let input = ProviderDecoder.integer(usage["input"]) ?? 0
        let cached = min(input, ProviderDecoder.integer(usage["cached"]) ?? 0)
        let output = ProviderDecoder.integer(usage["output"]) ?? 0
        let thinking = ProviderDecoder.integer(usage["thoughts"]) ?? 0
        let tool = ProviderDecoder.integer(usage["tool"]) ?? 0
        record(at: date, tokens: .init(input: input - cached + tool, output: output, cacheRead: cached, reasoning: thinking))
    }

    mutating func parseGeneric(_ raw: Object, at date: Date) {
        let msg = raw["message"] as? Object ?? raw
        if msg["role"] as? String == "user" { record(at: date, messages: 1) }
        guard msg["role"] as? String == "assistant", let usage = msg["usage"] as? Object else { return }
        if let m = cleanLabel(msg["model"]) { model = m }
        let tokens: UsageTokens
        if usage["input_tokens"] != nil {
            tokens = .claude(usage)
        } else {
            tokens = .init(input: ProviderDecoder.integer(usage["input"] ?? usage["prompt_tokens"]) ?? 0,
                           output: ProviderDecoder.integer(usage["output"] ?? usage["completion_tokens"]) ?? 0,
                           cacheRead: ProviderDecoder.integer(usage["cacheRead"]) ?? 0,
                           cacheWrite: ProviderDecoder.integer(usage["cacheWrite"]) ?? 0)
        }
        let cost = ProviderDecoder.number((usage["cost"] as? Object)?["total"])
        record(at: date, tokens: tokens, actualCost: cost)
    }

    mutating func remember(_ reading: UsageReading) {
        guard readings[reading.id].map({ $0.updatedAt <= reading.updatedAt }) ?? true else { return }
        readings[reading.id] = reading
    }

    @discardableResult
    mutating func record(at date: Date, tokens: UsageTokens = .init(), messages: Int = 0,
                         skills: [String: Int] = [:], actualCost: Double? = nil) -> String {
        guard tokens.total > 0 || messages > 0 || !skills.isEmpty else { return "" }
        let hour = floor(date.timeIntervalSince1970 / 3600)
        let key = "\(Int(hour))|\(account)|\(model)|\(session)"
        let row = UsageBucket(provider: provider, account: account, model: model, session: session,
                              date: Date(timeIntervalSince1970: hour * 3600), tokens: tokens, messages: messages,
                              skills: skills, actualCost: actualCost)
        if rows[key] != nil { rows[key]?.merge(row) } else { rows[key] = row }
        return key
    }

    func cleanLabel(_ value: Any?) -> String? {
        guard let value = value as? String, value.utf8.count <= 128, !value.isEmpty,
              !value.hasPrefix("sk-"), !value.hasPrefix("/"),
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }

    private func cleanSkill(_ value: Any?) -> String? {
        guard let name = cleanLabel(value),
              name.range(of: #"^[\p{L}\d._:@-]{1,96}\z"#, options: .regularExpression) != nil else { return nil }
        return name
    }
}
