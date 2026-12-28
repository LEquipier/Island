import Foundation
import IslandCore

extension UsageAlert {
    /// A new status replaces the previous status of the same window, while
    /// an independent weekly or monthly warning remains queued.
    var notificationKey: String {
        let category = windowLabel.map { "window/" + $0 } ?? kind.rawValue
        return UsageReading.id(provider, account) + "/usage/" + category
    }
}

/// Thresholds are edge-triggered per account, window and reset period.
struct UsageAlertBook: Codable {
    struct State: Codable {
        var value: Double
        var reset: Date?
        var announced: Set<Int> = []
        var announcedReset: Date?
    }
    private var states: [String: State] = [:]
    private var low: Set<String> = []
    private var cardCounts: [String: Int] = [:]
    private var cardAlarms: [String: Date] = [:]
    private var updated: [String: Date] = [:]

    /// Seeding a restored observation must be silent even if the separate
    /// alert ledger is missing or the process stopped between the two writes.
    /// Keep matching records intact so a due expiry reminder can still run.
    mutating func restore(_ reading: UsageReading, preferences: UsagePreferences, at now: Date) {
        guard updated[reading.id] != reading.updatedAt else { return }
        _ = evaluate(reading, preferences: preferences, at: now, baseline: true)
    }

    mutating func evaluate(_ reading: UsageReading, preferences p: UsagePreferences, at now: Date, baseline: Bool = false) -> [UsageAlert] {
        guard p.tracks(reading.provider), (reading.validUntil ?? .distantFuture) > now else { return [] }
        let key = reading.id
        if let last = updated[key], last > reading.updatedAt { return [] }
        var alerts: [UsageAlert] = []
        let isNew = updated[key] != reading.updatedAt
        updated[key] = reading.updatedAt
        var occurrences: [String: Int] = [:]
        for (index, window) in reading.windows.enumerated() {
            // Providers can omit a shorter window once it expires. Keep the
            // remaining window's state even when its position changes.
            let ordinal = occurrences[window.label, default: 0]
            occurrences[window.label] = ordinal + 1
            let id = key + "/limit/\(ordinal)/" + window.label
            if states[id] == nil {
                let oldID = key + "/window/\(index)/" + window.label
                states[id] = states.removeValue(forKey: oldID)
            }
            let was = states[id]
            var state = was ?? .init(value: window.usedPercent, reset: window.resetsAt)
            let allowed = (window.durationMinutes ?? 0) >= 10_080 ? p.warnLong : p.warnShort
            let advanced = state.reset.map { old in window.resetsAt.map { $0 > old.addingTimeInterval(60) } ?? false } ?? false
            let declined = window.usedPercent + 0.1 < state.value
            let nowZero = declined && window.usedPercent <= 0.01
            let expired = (state.reset ?? .distantFuture) <= now
            let recovered = isNew && (nowZero || (advanced && (declined || expired)))
            if recovered || expired {
                let due = state.reset ?? reading.updatedAt
                if state.announcedReset != due {
                    state.announcedReset = due
                    if !baseline && p.resetReminder && was != nil && (recovered || now.timeIntervalSince(due) < 3600) {
                        alerts.append(.init(title: reading.name + uText(" 额度已恢复", " limit reset"),
                                            message: window.label + uText(" 窗口已恢复可用", " window available"),
                                            provider: reading.provider, account: reading.account, kind: .restored,
                                            percent: 0, expiresAt: window.resetsAt, windowLabel: window.label))
                    }
                }
                if recovered { state.announced.removeAll() }
            }
            if advanced { state.announced.removeAll() }
            let current = window.usedPercent
            if (window.resetsAt ?? .distantFuture) > now && isNew {
                let crossed = Set(p.warningThresholds + [100]).filter { Double($0) <= current && !state.announced.contains($0) }
                if let highest = crossed.max() {
                    state.announced.formUnion(crossed)
                    if p.warnEnabled && allowed && !baseline {
                        let limit = highest >= 100
                        let title = reading.name + (limit ? uText(" 额度已用完", " limit reached") : uText(" 用量预警", " usage warning"))
                        let body = window.label + uText(" 窗口已使用 ", " window used ") + "\(window.percent(remaining: false))%"
                        alerts.append(.init(title: title, message: body, provider: reading.provider, account: reading.account,
                                            kind: limit ? .exhausted : .warning, percent: current, expiresAt: window.resetsAt,
                                            windowLabel: window.label))
                    }
                }
            }
            state.value = current
            state.reset = window.resetsAt
            states[id] = state
        }
        let thresholds = p.sources.first { $0.id == reading.provider }?.walletThresholds ?? [:]
        for (index, amount) in reading.balances.enumerated() {
            let wallet = UsageSource.walletKey(index: index, amount: amount)
            let id = key + "/balance/" + wallet
            let below = amount.value <= 0 || thresholds[wallet].map { amount.value < $0 } ?? false
            if below {
                if low.insert(id).inserted && p.warnEnabled && !baseline {
                    alerts.append(.init(title: reading.name + uText(" 余额不足", " low balance"),
                                        message: p.displayBalance(amount, provider: reading.provider), provider: reading.provider,
                                        account: reading.account, kind: .lowBalance))
                }
            } else { low.remove(id) }
        }
        if let cards = reading.resetCards?.available(at: now) {
            let old = cardCounts[key] ?? 0
            cardCounts[key] = cards.count
            if cards.count > old && p.cardReceived && !baseline {
                let count = cards.count - old
                let title = uText("新增 \(count) 张 \(reading.name) 重置卡", "\(count) new \(reading.name) reset card\(count == 1 ? "" : "s")")
                alerts.append(.init(title: title, message: uText("可用 \(cards.count) 张", "\(cards.count) available"),
                                    provider: reading.provider, account: reading.account, kind: .cardsAdded,
                                    expiresAt: cards.earliestExpiry, cardCount: count))
            }
            if p.cardExpiryEnabled, cards.count > 0, let deadline = cards.earliestExpiry, deadline > now {
                let remaining = deadline.timeIntervalSince(now)
                var due = false
                for hour in p.cardExpiryHours where remaining <= Double(hour) * 3600 {
                    let id = key + "/expiry/\(hour)"
                    if cardAlarms[id] != deadline { due = true; cardAlarms[id] = deadline }
                }
                if due && !baseline {
                    alerts.append(.init(title: reading.name + uText(" 重置卡即将过期", " reset cards expiring"),
                                        message: uText("还剩 ", "Expires in ") + UsageFormat.interval(remaining),
                                        provider: reading.provider, account: reading.account, kind: .cardsExpiring,
                                        expiresAt: deadline, cardCount: cards.count))
                }
            }
        }
        return alerts
    }

    mutating func forget(_ provider: String) {
        let prefix = provider + ":"
        states = states.filter { !$0.key.hasPrefix(prefix) }
        low = low.filter { !$0.hasPrefix(prefix) }
        cardCounts = cardCounts.filter { !$0.key.hasPrefix(prefix) }
        cardAlarms = cardAlarms.filter { !$0.key.hasPrefix(prefix) }
        updated = updated.filter { !$0.key.hasPrefix(prefix) }
    }
}

enum SoundEvent: String, CaseIterable, Codable, Sendable {
    case sessionStart, taskAcknowledge, taskComplete, taskError, inputRequired, idleReminder, resourceLimit, userSpam, usageWarning, usageReset
    var labels: (title: String, detail: String) {
        switch self {
        case .sessionStart: return (uText("会话开始", "Session start"), uText("开始新的 Agent 会话", "A new agent session starts"))
        case .taskAcknowledge: return (uText("任务确认", "Task sent"), uText("你发送了一条消息", "You send a message"))
        case .taskComplete: return (uText("任务完成", "Task complete"), uText("AI 完成了本轮回复", "The agent finishes a reply"))
        case .taskError: return (uText("任务错误", "Task error"), uText("回合失败或 API 错误", "Turn failure or API error"))
        case .inputRequired: return (uText("需要审批", "Input required"), uText("等待权限审批或回答问题", "Approval or an answer is needed"))
        case .idleReminder: return (uText("闲置提醒", "Waiting for input"), uText("AI 在等待你的输入", "The agent waits for input"))
        case .resourceLimit: return (uText("上下文限制", "Context limit"), uText("上下文窗口即将占满", "Context is almost full"))
        case .userSpam: return (uText("连续提交检测", "Repeated prompts"), uText("10 秒内发送了至少 3 条消息", "Three or more prompts in ten seconds"))
        case .usageWarning: return (uText("额度即将用完", "Usage warning"), uText("订阅额度接近上限", "Approaching a quota"))
        case .usageReset: return (uText("额度已刷新", "Usage reset"), uText("窗口已重置，额度恢复", "A quota window resets"))
        }
    }
    var cesp: String {
        switch self {
        case .sessionStart: return "session.start"
        case .taskAcknowledge: return "task.acknowledge"
        case .taskComplete: return "task.complete"
        case .taskError: return "task.error"
        case .inputRequired: return "input.required"
        case .idleReminder: return "idle.reminder"
        case .resourceLimit: return "resource.limit"
        case .userSpam: return "user.spam"
        case .usageWarning: return "resource.limit"
        case .usageReset: return "task.complete"
        }
    }
}

struct SessionNotificationGate {
    private struct Last {
        var phase: IslandPhase
        var warning: GoalWarning?
        var turn: String?
        var request: String
        var time: Date
        var prompt: String
        var highContext: Bool
        var submissions: [Date]
    }
    private var sessions: [String: Last] = [:]

    static func allows(_ event: IslandEvent, preferences: UsagePreferences, muted: Bool, now: Date = Date()) -> Bool {
        guard !muted, !event.initial, event.metadata["silent"] != "true",
              event.metadata["reminder"] == "true" || event.timestamp >= now.addingTimeInterval(-120),
              event.parentKey == nil || event.isAttention || preferences.notifyChildren else { return false }
        if event.isAttention { return preferences.expandOnAttention }
        return (event.phase == .completed || event.phase == .failed) && preferences.expandOnCompletion
    }

    mutating func next(_ event: IslandEvent, now: Date = Date()) -> SoundEvent? {
        if sessions.count > 512 { sessions = sessions.filter { now.timeIntervalSince($0.value.time) < 3600 } }
        let previous = sessions[event.key]
        let turn = event.metadata["turnID"]?.nonempty
        let changedTurn = turn != nil && previous?.turn != nil && turn != previous?.turn
        if let previous, previous.time > event.timestamp { return nil }
        // A delayed reminder is a replay, not a new observation. It must never
        // change the phase, request or submission history used for deduplication.
        if event.metadata["reminder"] == "true" {
            guard !event.initial, event.metadata["silent"] != "true", !changedTurn,
                  let previous, previous.phase == event.phase,
                  previous.request == (event.requestID ?? "") else { return nil }
            if let warning = GoalWarning(event) { return warning.sound }
            if event.phase == .failed { return .taskError }
            return event.isAttention ? .idleReminder : .taskComplete
        }
        let context = event.metadata["contextPercent"].flatMap(Double.init).map { $0 >= 95 } ?? previous?.highContext ?? false
        let request = event.requestID ?? ""
        let prompt = event.prompt.nonempty.map { localID($0) } ?? previous?.prompt ?? ""
        var submissions = (previous?.submissions ?? []).filter { now.timeIntervalSince($0) < 10 }
        let warning = GoalWarning(event)
        let fresh = changedTurn || previous?.phase != event.phase || previous?.warning != warning ||
            (event.phase.interactive && previous?.request != request)
        let submitted = event.phase == .working && !event.prompt.isEmpty && (prompt != previous?.prompt || fresh)
        if submitted && !event.initial && event.metadata["silent"] != "true"
            && event.timestamp > now.addingTimeInterval(-120) {
            submissions.append(now)
        }
        sessions[event.key] = .init(phase: event.phase, warning: warning, turn: turn ?? previous?.turn, request: request, time: event.timestamp, prompt: prompt,
                                    highContext: context, submissions: submissions)
        if event.phase == .ended { sessions.removeValue(forKey: event.key); return nil }
        guard !event.initial, event.metadata["silent"] != "true" else { return nil }
        guard event.timestamp > now.addingTimeInterval(-120) else { return nil }
        if context && previous?.highContext == false && event.phase.active { return .resourceLimit }
        if submitted { return submissions.count >= 3 ? .userSpam : .taskAcknowledge }
        guard fresh else { return nil }
        if let warning { return warning.sound }
        switch event.phase {
        case .started: return .sessionStart
        case .approval, .question, .plan: return .inputRequired
        case .waiting: return .idleReminder
        case .completed: return .taskComplete
        case .failed: return .taskError
        case .idle, .working, .ended: return nil
        }
    }
}
