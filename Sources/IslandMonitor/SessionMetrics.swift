import Foundation
import IslandCore

/// Prefers a native rate, then an API duration, then observed per-turn tokens over
/// elapsed wall time. Never derive tokens from character counts or a guessed model size.
struct OutputMeter {
    private var began: Date?
    private var nativeRate: Double?
    private var turnTotal: Double?
    private var total = 0.0
    private var contributions: [String: Double] = [:]
    private var observedAt: Date?
    private var threadBaseline: Double?
    private var lastThreadOutput: Double?

    mutating func start(_ at: Date?) {
        began = at
        nativeRate = nil
        turnTotal = nil
        total = 0
        contributions.removeAll(keepingCapacity: true)
        observedAt = nil
        threadBaseline = lastThreadOutput
    }

    mutating func consume(_ value: Object, time: Date?, messageID: String = "", turn: Bool = false, thread: Bool = false) {
        if let rate = value.number("outputTokensPerSecond", "output_tokens_per_second", "tokens_per_second", "tokensPerSecond", "outputSpeed"), rate > 0 {
            nativeRate = rate
        }
        guard let count = value.number("output_tokens", "outputTokens", "output", "completion_tokens", "candidatesTokenCount", "candidates"), count >= 0 else { return }
        if thread {
            defer { lastThreadOutput = count }
            if let baseline = threadBaseline, count >= baseline, turnTotal == nil {
                total = count - baseline
                observedAt = time
            }
            return
        }
        if let ms = value.number("generation_ms", "generationMs", "output_duration_ms", "outputDurationMs"), ms >= 100 {
            nativeRate = count * 1000 / ms
        }
        if turn {
            turnTotal = count
        } else if !messageID.isEmpty {
            let key = messageID.clipped(240)
            let previous = contributions[key] ?? 0
            if contributions.count >= 512 { contributions.removeAll(keepingCapacity: true) }
            if count > previous {
                total += count - previous
                contributions[key] = count
            }
        } else {
            total = count
        }
        if count > 0 { observedAt = time }
    }

    func annotate(_ metadata: inout [String: String]) {
        let tokens = turnTotal ?? total
        if tokens > 0 { metadata["turnOutputTokens"] = MonitorTime.integer(tokens) }
        let rate: Double
        if let nativeRate, nativeRate.isFinite, nativeRate > 0 {
            rate = nativeRate
            metadata["outputSpeedSource"] = "reported"
        } else {
            guard tokens > 0, let began, let observedAt else { return }
            let duration = observedAt.timeIntervalSince(began)
            guard duration >= 0.2, duration <= 86400 else { return }
            rate = tokens / duration
            metadata["outputSpeedSource"] = "elapsed"
        }
        guard rate.isFinite, rate >= 0.05, rate <= 100_000 else { return }
        metadata["outputSpeed"] = String(format: "%.1f", locale: Locale(identifier:"en_US_POSIX"), rate)
    }
}

struct GoalProgress {
    private(set) var objective = ""
    private(set) var status = ""
    private(set) var budget: Double?
    private(set) var used: Double?
    private(set) var elapsed: Double?
    private(set) var updated: Date?

    mutating func command(_ text: String, at time: Date?) {
        var text = text.trimmed
        if text.contains("<command-name>/goal</command-name>"),
           let start = text.range(of: "<command-args>"), let end = text.range(of: "</command-args>", range: start.upperBound..<text.endIndex) {
            text = "/goal " + String(text[start.upperBound..<end.lowerBound])
        }
        guard text.hasPrefix("/goal ") || text.hasPrefix("/goal\n") else { return }
        let action = String(text.dropFirst(5)).trimmed
        switch action.lowercased() {
        case "", "status", "show", "edit": return
        case "pause": status = "paused"
        case "resume", "continue": status = "active"
        case "done", "complete": status = "complete"
        case "stop", "off", "clear", "cancel", "remove", "reset", "none":
            self = Self()
            status = "cleared"
        default:
            objective = MonitorText.clean(action, max: 2_000)
            status = "active"
            budget = nil
            used = nil
            elapsed = nil
        }
        updated = time
    }

    mutating func consume(_ data: Object, state: String = "", at time: Date?) {
        let current = data.object("goal").isEmpty ? data : data.object("goal")
        let label = current.string("objective", "goal", "text", "title", "description")
        if !label.isEmpty {
            let next = MonitorText.clean(label, max: 2_000)
            if !objective.isEmpty && objective != next { self = Self() }
            objective = next
        }
        let incoming = state.nonEmpty ?? current.string("status", "state")
        switch incoming.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "active", "started", "working", "running", "in_progress", "resumed": status = "active"
        case "paused", "on_hold", "pause": status = "paused"
        case "failed", "blocked", "error": status = "blocked"
        case "budget_limited", "budgetlimited", "budget_exceeded": status = "budget_limited"
        case "usage_limited", "usagelimited", "rate_limited": status = "usage_limited"
        case "completed", "done", "met", "achieved", "complete", "success": status = "complete"
        case "removed", "cleared", "cancelled", "canceled", "deleted":
            self = Self()
            status = "cleared"
            updated = time
            return
        default: break
        }
        if current["tokenBudget"] is NSNull || current["token_budget"] is NSNull { budget = nil }
        else { budget = current.number("token_budget", "tokenBudget", "budget") ?? budget }
        used = current.number("tokens_used", "tokensUsed", "usedTokens") ?? used
        elapsed = current.number("time_used_seconds", "timeUsedSeconds", "elapsedSeconds") ?? elapsed
        updated = time
    }

    func annotate(_ metadata: inout [String: String]) {
        guard !objective.isEmpty || !status.isEmpty else { return }
        if status == "cleared" { metadata["goal"] = "" }
        else { metadata.put("goal", objective) }
        metadata.put("goalStatus", status)
        if let updated { metadata["goalUpdatedAt"] = MonitorTime.integer(updated.timeIntervalSince1970 * 1000) }
        if let budget, budget > 0 { metadata["goalTokenBudget"] = MonitorTime.integer(budget) }
        if let used, used >= 0 { metadata["goalTokensUsed"] = MonitorTime.integer(used) }
        if let elapsed, elapsed >= 0 { metadata["goalElapsed"] = MonitorTime.integer(elapsed) }
        if let budget, budget > 0, let used, used >= 0 {
            metadata["goalBudgetPercent"] = MonitorTime.integer(min(100, 100 * used / budget))
        }
    }
}

extension SessionRecord {
    mutating func noteGoal(_ row: Object, time: Date?) -> Bool {
        let kind = row.string("type", "event").lowercased().replacingOccurrences(of: ".", with: "_").replacingOccurrences(of: "/", with: "_")
        let payload = row.object("data").isEmpty ? row : row.object("data")
        switch kind {
        case "goal", "goal_updated", "goal_update", "thread_goal_updated", "goal_progress", "goal_status", "goal_status_changed", "goal_changed":
            goal.consume(payload, at: time)
        case "goal_start", "goal_started", "goal_created", "goal_set", "goal_resumed": goal.consume(payload,state:"active",at:time)
        case "goal_completed", "goal_complete", "goal_met": goal.consume(payload,state:"complete",at:time)
        case "goal_cleared", "goal_cancelled", "goal_removed", "thread_goal_cleared": goal.consume([:],state:"cleared",at:time)
        case "goal_pause", "goal_paused": goal.consume(payload,state:"paused",at:time)
        case "goal_failed", "goal_blocked": goal.consume(payload,state:"blocked",at:time)
        case "goal_budget_limited", "goal_budget_exceeded": goal.consume(payload, state: "budget_limited", at: time)
        case "goal_usage_limited", "goal_rate_limited": goal.consume(payload, state: "usage_limited", at: time)
        default: return false
        }
        return true
    }

    mutating func noteUsage(_ value: Object, time: Date?, id: String = "", turn: Bool = false) {
        guard !value.isEmpty else { return }
        let capacity = value.number("contextWindow", "context_window", "maxContextTokens", "context_window_size", "model_context_window")
        usage(value, limit: capacity)
        meter.consume(value, time: time, messageID: id, turn: turn)
        if let fraction = value.number("context_usage", "contextUsage"), fraction >= 0, fraction <= 1 {
            event.metadata["contextPercent"] = MonitorTime.integer(fraction * 100)
        } else if let percent = value.number("used_percentage", "contextPercent"), percent >= 0, percent <= 100 {
            event.metadata["contextPercent"] = MonitorTime.integer(percent)
        }
    }
}
