import Foundation

extension String {
    public var nonempty: String? { isEmpty ? nil : self }
    public var oneLine: String {
        // Stop on the first useful line. A transcript can contain thousands
        // of later lines which are never presented in a session row.
        guard !isEmpty else { return "" }
        var head = startIndex
        var seen = 0
        var cursor = startIndex
        while cursor < endIndex && seen < 1000 {
            if self[cursor].isNewline {
                let value = self[head..<cursor].trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
                head = index(after: cursor)
            }
            formIndex(after: &cursor)
            seen += 1
        }
        return self[head..<cursor].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension IslandEvent {
    private static let agentNames = [
        "claude": "Claude", "codex": "Codex", "gemini": "Gemini", "agy": "Antigravity",
        "opencode": "OpenCode", "mimocode": "MiMoCode", "dsh": "DSH", "qoderwork": "QoderWork",
        "grok": "Grok", "kiro": "Kiro", "zcode": "ZCode", "kimi": "Kimi", "kimicode": "Kimi Code",
        "qwenwork": "QwenWork", "codebuddy": "CodeBuddy", "workbuddy": "WorkBuddy", "gajae": "Gajae",
        "ohmypi": "Oh My Pi", "copilot": "Copilot", "deepseek": "DeepSeek", "openclaw": "OpenClaw",
        "doubao": "Doubao Work", "claude-desktop": "Claude", "vibe": "Vibe",
    ]
    public var agentName: String {
        return metadata["displayName"]?.nonempty ?? metadata["agentName"]?.nonempty ?? Self.agentNames[
            agent.lowercased()]
            ?? (agent.prefix(1).uppercased() + agent.dropFirst())
    }
    public var projectName: String {
        if let v = metadata["project"]?.nonempty { return v }
        guard cwd.hasPrefix("/"), cwd != "/" else { return "" }
        return (cwd as NSString).lastPathComponent
    }
    public var hostName: String {
        let name =
            metadata["host_label"]?.nonempty ?? metadata["hostLabel"]?.nonempty ?? metadata["host"]?.nonempty
            ?? metadata["terminal"] ?? ""
        return [
            "com.apple.Terminal": "Terminal", "com.googlecode.iterm2": "iTerm", "iTerm2": "iTerm",
            "com.mitchellh.ghostty": "Ghostty", "com.microsoft.VSCode": "VS Code",
        ][name] ?? name
    }
    public var isAttention: Bool { phase.interactive || phase == .waiting }
    public var initial: Bool { metadata["initial"] == "true" }
    public var parentKey: String? {
        guard let parentID = metadata["parentID"]?.nonempty, parentID != sessionID else { return nil }
        return agent.lowercased() + ":" + parentID
    }
    public var requestID: String? { metadata["requestID"]?.nonempty }
}

public struct SessionFilter: Codable, Equatable, Identifiable, Sendable {
    public enum Field: String, CaseIterable, Codable, Sendable { case cwd, prompt }
    public enum Match: String, CaseIterable, Codable, Sendable { case contains, prefix, equals }
    public var id = UUID()
    public var field: Field
    public var match: Match
    public var value: String
    public var enabled: Bool
    public init(_ value: String, field: Field = .cwd, match: Match = .contains, enabled: Bool = true) {
        self.field = field
        self.match = match
        self.value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        self.enabled = enabled
    }
    public func matches(_ session: IslandSession) -> Bool {
        guard enabled, !value.isEmpty else { return false }
        let text = field == .cwd ? session.event.cwd : session.firstPrompt
        switch match {
        case .contains: return text.localizedCaseInsensitiveContains(value)
        case .prefix: return text.lowercased().hasPrefix(value.lowercased())
        case .equals: return text.caseInsensitiveCompare(value) == .orderedSame
        }
    }
}

public enum SilencePreset: String, CaseIterable, Codable, Sendable {
    case codexMemory, memoryPrompt, background, chronicle, suggestions, gitHelper, claudeMem, craftTitle
    public var title: String {
        switch self {
        case .codexMemory: return "Codex Memory Writer · cwd"
        case .memoryPrompt: return "Codex Memory Writer · prompt"
        case .background: return IslandText.t("Codex 内部后台任务", "Codex internal workers")
        case .chronicle: return "Codex Chronicle Memory Summary"
        case .suggestions: return IslandText.t("Codex 首页推荐提示", "Codex App suggestions")
        case .gitHelper: return IslandText.t("Codex Git 助手", "Codex Git helper")
        case .claudeMem: return "Claude-Mem"
        case .craftTitle: return IslandText.t("Craft 会话自动命名", "Craft titles")
        }
    }
    public var example: String {
        switch self {
        case .codexMemory: return "/.codex/memories"
        case .memoryPrompt: return "## Memory Writing Agent"
        case .background: return "review / memory_consolidation"
        case .chronicle: return "Chronicle Memory Summary"
        case .suggestions: return "Generate follow-up suggestions"
        case .gitHelper: return "Generate a commit message"
        case .claudeMem: return "You are a Claude-Mem"
        case .craftTitle: return "Generate a short title for this conversation"
        }
    }
    private static func memoryDirectory(_ path: String) -> Bool {
        guard path.contains("/memories") else { return false }
        for directory in ["/.codex/memories", "/.codex/memories_v2"] {
            if path.hasSuffix(directory) || path.contains(directory + "/") { return true }
        }
        // Orca's managed profiles have a separate CODEX_HOME, without ".codex".
        guard let range = path.range(of: "/Library/Application Support/orca/codex-accounts/") else { return false }
        let parts = path[range.upperBound...].split(separator: "/", maxSplits: 3)
        return parts.count >= 3 && UUID(uuidString: String(parts[0])) != nil && parts[1] == "home"
            && (parts[2] == "memories" || parts[2] == "memories_v2")
    }

    private static func consolidationPrompt(_ text: String) -> Bool {
        let prefix = "consolidate the supplied rollout summaries into "
        guard text.hasPrefix(prefix) else { return false }
        let destination = text.dropFirst(prefix.count)
        return destination.hasPrefix("`memory_summary.md`") || destination.hasPrefix("memory_summary.md ")
            || destination == "memory_summary.md"
    }

    public func matches(_ s: IslandSession) -> Bool {
        let role = s.event.metadata["role"] ?? ""
        let text = s.filterPrefix
        switch self {
        case .codexMemory:
            return s.event.agent == "codex" && Self.memoryDirectory(s.event.cwd)
        case .memoryPrompt:
            if text.hasPrefix(example.lowercased()) { return true }
            guard s.event.agent == "codex" else { return false }
            if Self.consolidationPrompt(text) { return true }
            return text.isEmpty && Self.consolidationPrompt(s.event.title.prefix(160).lowercased())
        case .background:
            return s.event.agent == "codex" && ["review", "memory_consolidation", "memory_writer"].contains(role)
        case .chronicle:
            return text.contains(example.lowercased()) || s.event.cwd.contains("/chronicle/dev-experiments")
        case .suggestions:
            return s.event.agent == "codex"
                && (text.hasPrefix(example.lowercased()) || role == "suggestions"
                    || text.hasPrefix("generate personalized suggestions"))
        case .gitHelper:
            return s.event.agent == "codex" && (text.hasPrefix(example.lowercased()) || role == "git_helper")
        case .claudeMem: return text.hasPrefix(example.lowercased()) || s.event.cwd.contains("/.claude-mem/")
        default: return text.hasPrefix(example.lowercased())
        }
    }
}

public struct SessionLabels: Codable, Equatable, Sendable {
    public var pinned: [String] = []
    public var names: [String: String] = [:]
    public var archived: [String: Date] = [:]
    // Optional for previously saved boards. Persist dates only, never transcripts.
    public var retainedAt: [String: Date]?
    public var unread: [String: Date] = [:]
    public init() {}
    public mutating func trim(before date: Date) {
        retainedAt = retainedAt?.filter { $0.value >= date }
        archived = archived.filter { $0.value >= date }
        unread = unread.filter { $0.value >= date }
    }
}

public struct IslandSession: Identifiable, Sendable, Equatable {
    public private(set) var id: String
    public var event: IslandEvent {
        didSet {
            if event.agent != oldValue.agent || event.sessionID != oldValue.sessionID { id = event.key }
        }
    }
    public var created: Date
    fileprivate var turnStart: Date?
    fileprivate var approximateStart = false
    public var firstPrompt: String {
        didSet {
            if firstPrompt != oldValue {
                filterPrefix = firstPrompt.prefix(320).lowercased()
                firstLine = firstPrompt.oneLine
            }
        }
    }
    fileprivate private(set) var filterPrefix: String
    private var firstLine: String
    public var lastActivity: Date
    public var unread = false
    public var pinned = false
    public var customName = ""
    public var history: [IslandEvent] = []
    public var pending: [IslandEvent] = []
    public var current: IslandEvent { pending.first ?? event }
    public var phase: IslandPhase { pending.first?.phase ?? event.phase }
    /// A completed or idle parent can leave the live board before its worker.
    public func foldedUnder(_ parent: IslandSession) -> Bool {
        !current.isAttention && !(phase.active && (parent.phase.finished || parent.phase == .idle))
    }

    public var title: String {
        customName.nonempty ?? current.title.oneLine.nonempty ?? firstLine.nonempty
            ?? current.metadata["fallback_title"]?.nonempty ?? current.projectName.nonempty ?? current.agentName
    }
    public init(event: IslandEvent) {
        self.id = event.key
        self.event = event
        self.created = event.timestamp
        self.lastActivity = event.timestamp
        self.firstPrompt = event.prompt
        self.firstLine = event.prompt.oneLine
        self.filterPrefix = event.prompt.prefix(320).lowercased()
    }
}

/// Keeps metadata separate from callbacks. Only the app owns live IPC responders.
public struct SessionBoard: Sendable {
    public private(set) var sessions: [String: IslandSession] = [:]
    public private(set) var labels: SessionLabels
    private var ended: [String: Date] = [:]
    // Only the row affected by an event needs refiltering and reinsertion.
    // Keep inactive children indexed even if their parent has not arrived yet.
    private var order = [String]()
    private var filtered = Set<String>()
    private var parentByID = [String: String]()
    private var childrenByID = [String: Set<String>]()
    public var rules: [SessionFilter] = [] { didSet { if oldValue != rules { refilter() } } }
    public var presets = Set(SilencePreset.allCases) { didSet { if oldValue != presets { refilter() } } }
    public var hiddenHosts: Set<String> = [] { didSet { if oldValue != hiddenHosts { refilter() } } }
    public var capacity: Int = 200
    public init(labels: SessionLabels = .init()) { self.labels = labels }

    public func isFiltered(_ s: IslandSession) -> Bool {
        if labels.archived[s.id] != nil { return true }
        if hiddenHosts.contains(s.event.metadata["hostBundleID"] ?? "") { return true }
        if rules.contains(where: { $0.matches(s) }) || presets.contains(where: { $0.matches(s) }) { return true }
        return false
    }
    private mutating func refilter() {
        filtered = Set(sessions.compactMap { key, entry in isFiltered(entry) ? key : nil })
    }
    func isHidden(_ id: String) -> Bool { filtered.contains(id) }
    private mutating func unlink(_ id: String) {
        if let index = order.firstIndex(of: id) { order.remove(at: index) }
        if let parent = parentByID.removeValue(forKey: id) {
            childrenByID[parent]?.remove(id)
            if childrenByID[parent]?.isEmpty == true { childrenByID.removeValue(forKey: parent) }
        }
        filtered.remove(id)
    }
    private mutating func store(_ entry: IslandSession) {
        let key = entry.id
        if sessions[key] != nil { unlink(key) }
        sessions[key] = entry
        if isFiltered(entry) { filtered.insert(key) }
        if let parent = entry.current.parentKey {
            parentByID[key] = parent
            childrenByID[parent, default: []].insert(key)
        }
        var low = 0
        var high = order.count
        while low < high {
            let mid = (low + high) / 2
            if let other = sessions[order[mid]], Self.before(other, entry) { low = mid + 1 } else { high = mid }
        }
        order.insert(key, at: low)
    }
    private mutating func discard(_ key: String) {
        unlink(key)
        sessions.removeValue(forKey: key)
    }
    public var visible: [IslandSession] { visible(holding: nil) }

    /// Keep existing rows under the pointer or keyboard in place. New rows
    /// retain board priority. Always recheck filtering and parent visibility.
    public func visible(holding held: [String]?, liveBoard: Bool = false) -> [IslandSession] {
        var output = [IslandSession]()
        output.reserveCapacity(order.count)
        func appendVisible(_ key: String) {
            guard !filtered.contains(key), let entry = sessions[key] else { return }
            if let parent = parentByID[key], !filtered.contains(parent), let owner = sessions[parent],
               liveBoard ? entry.foldedUnder(owner) : !entry.current.isAttention { return }
            output.append(entry)
        }
        if let held, !held.isEmpty {
            var seen = Set<String>(minimumCapacity: held.count)
            for key in held where seen.insert(key).inserted { appendVisible(key) }
            if output.count < order.count {
                for key in order where !seen.contains(key) { appendVisible(key) }
            }
        } else {
            for key in order { appendVisible(key) }
        }
        return output
    }
    public func children(of key: String) -> [IslandSession] {
        guard let group = childrenByID[key] else { return [] }
        return group.compactMap { filtered.contains($0) ? nil : sessions[$0] }.sorted(by: Self.before)
    }
    private static func before(_ a: IslandSession, _ b: IslandSession) -> Bool {
        func priority(_ s: IslandSession) -> Int {
            if s.phase.interactive { return 0 }
            if s.phase == .waiting { return 1 }
            if s.pinned { return 2 }
            if s.phase.active { return 3 }
            if s.unread { return 4 }
            return 5
        }
        let pa = priority(a)
        let pb = priority(b)
        if pa != pb { return pa < pb }
        if a.lastActivity != b.lastActivity { return a.lastActivity > b.lastActivity }
        return a.id < b.id
    }
    private static func merging(_ patch: IslandEvent, with previous: IslandEvent?) -> IslandEvent {
        guard let old = previous else { return patch }
        var e = patch
        if e.cwd.isEmpty { e.cwd = old.cwd }
        if e.model.isEmpty { e.model = old.model }
        if e.title.isEmpty { e.title = old.title }
        let changedTurn =
            patch.metadata["turnID"]?.nonempty.map { t in
                old.metadata["turnID"]?.nonempty.map { $0 != t } ?? false
            } ?? false
        if e.prompt.isEmpty && !changedTurn { e.prompt = old.prompt }
        // A later, bodyless status hook can confirm a completed log entry.
        // Keep its result only when there is no evidence of another turn.
        if e.phase.finished && e.phase == old.phase && e.message.isEmpty && !changedTurn,
            e.prompt == old.prompt, patch.metadata["turnID"]?.nonempty == nil || old.metadata["turnID"]?.nonempty != nil
        {
            e.message = old.message
        }
        var meta = old.metadata
        for key in [
            "turnStartedAt", "turnElapsed", "turnEstimated",
            "requestID", "resolvedRequestID", "initial", "diff", "plan", "allowSession", "warning", "error", "reason",
            "requestTimeout", "interactive", "jumpOnly", "replyOptions", "followUp", "permissions", "sessionRule",
            "workingDirectory", "hookEvent", "usageJSON", "usageSource", "autoReview", "webElicitation", "compact",
        ] {
            meta.removeValue(forKey: key)
        }
        if changedTurn
            || patch.phase.active
                && (old.phase.finished || !patch.prompt.isEmpty && patch.prompt != old.prompt
                    || patch.metadata["turnID"].map { $0 != old.metadata["turnID"] } == true)
        {
            for key in [
                "tasks", "files", "outputSpeed", "outputSpeedSource", "goal", "goalStatus", "goalBudgetPercent",
                "goalTokensUsed", "goalTokenBudget", "goalElapsed", "goalUpdatedAt",
            ] { meta.removeValue(forKey: key) }
        }
        if patch.metadata["goalStatus"] == "cleared" || patch.metadata["goal"].map({ $0 != meta["goal"] }) == true {
            for k in [
                "goal", "goalStatus", "goalBudgetPercent", "goalTokensUsed", "goalTokenBudget", "goalElapsed",
                "goalUpdatedAt",
            ] { meta.removeValue(forKey: k) }
        }
        if let previous = meta["files"], let latest = patch.metadata["files"], previous != latest,
            let older = try? JSONDecoder().decode([String].self, from: Data(previous.utf8)),
            let newer = try? JSONDecoder().decode([String].self, from: Data(latest.utf8))
        {
            var seen = Set<String>()
            let files = (newer + older).filter { $0.utf8.count < 2048 && seen.insert($0).inserted }.prefix(32)
            if let combined = try? JSONEncoder().encode(Array(files)) {
                e.metadata["files"] = String(decoding: combined, as: UTF8.self)
            }
        }
        e.metadata = meta.merging(e.metadata) { _, v in v }
        return e
    }

    /// Returns identifiers of requests invalidated by a turn ending, a disconnect or a cancel.
    @discardableResult public mutating func ingest(_ event: IslandEvent, interactive: Bool = false) -> [String] {
        guard !event.agent.isEmpty, !event.sessionID.isEmpty else { return [] }
        var retired: [String] = []
        let id = event.key
        if let lastEnd = ended[id] {
            if lastEnd >= event.timestamp { return [event.requestID].compactMap { $0 } }
            ended.removeValue(forKey: id)
        }
        let old = sessions[id]
        var session = old ?? IslandSession(event: event)
        var e = Self.merging(event, with: old?.event)
        if let id = e.metadata["resolvedRequestID"], session.pending.contains(where: { $0.requestID == id }) {
            Self.remove(id, from: &session, resumed: true)
            retired.append(id)
        }
        if interactive && event.timestamp < session.lastActivity
            && (session.event.phase.finished
                || (event.metadata["turnID"] != nil && session.event.metadata["turnID"] != nil
                    && event.metadata["turnID"] != session.event.metadata["turnID"]))
        {
            if let id = event.requestID { retired.append(id) }
            store(session)
            return retired
        }
        let outOfOrder = event.timestamp < session.lastActivity && !interactive
        if outOfOrder {
            var previous = session.event
            if previous.prompt.isEmpty { previous.prompt = e.prompt }
            if previous.title.isEmpty { previous.title = e.title }
            if previous.cwd.isEmpty { previous.cwd = e.cwd }
            session.event = previous
            if session.firstPrompt.isEmpty { session.firstPrompt = e.prompt }
            session.created = min(session.created, e.timestamp)
            store(session)
            return retired
        }
        if let turn = event.metadata["turnID"]?.nonempty, let previous = old?.event.metadata["turnID"]?.nonempty,
            turn != previous && !event.initial
        {
            // A turn change is authoritative only when both sides have a turn ID.
            retired += session.pending.filter { $0.metadata["turnID"] == previous }.compactMap(\.requestID)
            session.pending.removeAll { $0.metadata["turnID"] == previous }
        }
        if e.phase.finished {
            retired += session.pending.compactMap(\.requestID)
            session.pending.removeAll()
        }
        if e.phase == .ended {
            labels.retainedAt?[id] = nil
            ended[id] = e.timestamp
            if ended.count > 512, let oldest = ended.min(by: { $0.value < $1.value })?.key { ended[oldest] = nil }
            discard(id)
            labels.unread.removeValue(forKey: id)
            return retired
        }
        if interactive, e.phase.interactive, let requestID = e.requestID {
            if let index = session.pending.firstIndex(where: { $0.requestID == requestID }) {
                session.pending[index] = e
            } else {
                session.pending.append(e)
            }
        }
        if let archived = labels.archived[id] {
            // A log replay, progress update or late completion isn't a new conversation.
            let turn = event.metadata["turnID"]?.nonempty
            let previous = old?.event.metadata["turnID"]?.nonempty
            let startsTurn = event.metadata["hookEvent"] == "UserPromptSubmit"
                || (turn != nil && previous != nil && turn != previous)
                || (!event.prompt.isEmpty && event.prompt != old?.event.prompt)
                || (old?.phase.finished == true && (turn == nil || turn != previous))
                || (old == nil && event.phase == .started)
            if !session.pending.isEmpty || (!event.initial && event.timestamp > archived
                && (event.isAttention || (event.phase.active && startsTurn))) {
                labels.archived.removeValue(forKey: id)
            }
        }
        if session.firstPrompt.isEmpty { session.firstPrompt = e.prompt }
        let previousTurn = old?.event.metadata["turnID"]?.nonempty
        let nextTurn = event.metadata["turnID"]?.nonempty
        let differentTurn = previousTurn != nil && nextTurn != nil && previousTurn != nextTurn
        if e.phase == .idle, let old, old.event.phase.finished {
            // A bodyless idle signal after Stop is not a new turn. Keep the
            // original result and timestamp so repeated signals cannot extend it.
            if !differentTurn, event.metadata["hookEvent"] != "SessionStart",
                event.metadata["resolvedRequestID"] == nil, old.pending.isEmpty,
                event.message.isEmpty, event.prompt.isEmpty || event.prompt == old.event.prompt {
                return retired
            }
            labels.unread.removeValue(forKey: id)
            labels.retainedAt?[id] = nil
        }
        // Measure one turn, not the age of a long-lived session. A final log
        // record can arrive after the completion hook; preserve that first end.
        e.metadata.removeValue(forKey: "turnElapsed")
        e.metadata.removeValue(forKey: "turnEstimated")
        let submitted = event.metadata["hookEvent"] == "UserPromptSubmit"
        let newPrompt = !event.prompt.isEmpty && event.prompt != old?.event.prompt && old?.event.prompt.isEmpty == false
        if differentTurn || e.phase == .idle || (e.phase.active && (old?.event.phase.finished == true || newPrompt)) {
            session.turnStart = nil
        }
        if let start = event.metadata["turnStartedAt"].flatMap(Double.init), start.isFinite,
           start > 0, start <= e.timestamp.timeIntervalSince1970 {
            session.turnStart = Date(timeIntervalSince1970: start)
            session.approximateStart = false
        } else if e.phase.active && !event.initial && (session.turnStart == nil || submitted && (session.approximateStart || old?.event.metadata["hookEvent"] != "UserPromptSubmit")) {
            session.turnStart = e.timestamp
            session.approximateStart = !submitted && e.phase != .started
        }
        if e.phase == .completed || e.phase == .failed {
            if !differentTurn, old?.event.phase == e.phase, let prior = old?.event.metadata["turnElapsed"] {
                e.metadata["turnElapsed"] = prior
                e.metadata["turnEstimated"] = old?.event.metadata["turnEstimated"]
            } else if let start = session.turnStart {
                let elapsed = e.timestamp.timeIntervalSince(start)
                if elapsed > 0 && elapsed.isFinite {
                    e.metadata["turnElapsed"] = String(elapsed)
                    if session.approximateStart { e.metadata["turnEstimated"] = "true" }
                }
            }
            session.turnStart = nil
        }
        if e.phase.finished, old?.event.phase != e.phase || differentTurn {
            if !e.initial || (old == nil && e.timestamp > (labels.retainedAt?[id] ?? .distantFuture)) {
                labels.retainedAt?[id] = nil
            }
            if !e.initial && e.metadata["goalStatus"] != "active" { labels.unread[id] = e.timestamp }
            if !e.message.isEmpty || !e.prompt.isEmpty || nextTurn != nil {
                session.history.append(e)
                session.history = Array(session.history.suffix(12))
            }
        } else if e.phase.finished && !e.message.isEmpty {
            // A log may deliver the final body after the hook already ended this turn.
            if session.history.isEmpty || nextTurn != nil && session.history.last?.metadata["turnID"] != nextTurn {
                session.history = Array((session.history + [e]).suffix(12))
            } else if session.history.last?.message != e.message ||
                (session.history.last?.metadata["turnElapsed"] == nil && e.metadata["turnElapsed"] != nil) {
                session.history[session.history.count - 1] = e
            }
        } else if e.phase.active || e.isAttention {
            labels.retainedAt?[id] = nil
            labels.unread.removeValue(forKey: id)
        }
        session.unread = labels.unread[id] != nil
        session.pinned = labels.pinned.contains(id)
        session.customName = labels.names[id] ?? ""
        session.event = e
        session.lastActivity = max(session.lastActivity, e.timestamp)
        store(session)
        if sessions.count > capacity {
            let excess = sessions.count - capacity
            let stale = sessions.values.filter {
                !$0.pinned && $0.pending.isEmpty && !$0.phase.active && !$0.current.isAttention
                    && !($0.phase == .failed && $0.unread)
            }
            .sorted { $0.lastActivity < $1.lastActivity }
            for entry in stale.prefix(excess) { discard(entry.id) }
        }
        return retired
    }

    @discardableResult public mutating func resolve(_ requestID: String, resumed: Bool = true) -> String? {
        guard let id = sessions.first(where: { $0.value.pending.contains { $0.requestID == requestID } })?.key,
            var s = sessions[id]
        else { return nil }
        Self.remove(requestID, from: &s, resumed: resumed)
        store(s)
        return id
    }
    private static func remove(_ requestID: String, from s: inout IslandSession, resumed: Bool) {
        s.pending.removeAll { $0.requestID == requestID }
        if s.event.requestID == requestID, let next = s.pending.first {
            s.event = next
            return
        }
        if s.event.requestID == requestID || s.event.phase.interactive && s.pending.isEmpty {
            s.event.phase = resumed ? .working : .waiting
            for key in [
                "requestID", "sessionRule", "allowSession", "diff", "permissions", "plan", "jumpOnly", "interactive",
                "requestTimeout", "webElicitation",
            ] {
                s.event.metadata.removeValue(forKey: key)
            }
            s.event.questions.removeAll()
            s.event.tool = ""
            s.event.command = ""
            s.event.message = ""
        }
    }
    public mutating func forget(_ id: String) {
        guard sessions[id]?.pending.isEmpty == true else { return }
        discard(id)
    }
    public mutating func read(_ id: String, at date: Date = .now) {
        if let entry = sessions[id], entry.phase.finished {
            if labels.retainedAt == nil { labels.retainedAt = [:] }
            labels.retainedAt?[id] = date
        }
        labels.unread.removeValue(forKey: id)
        if var entry = sessions[id], entry.unread {
            entry.unread = false
            store(entry)
        }
    }
    public mutating func rename(_ id: String, to name: String) {
        let title = String(name.oneLine.prefix(160))
        labels.names[id] = title.nonempty
        sessions[id]?.customName = title
    }
    public mutating func togglePin(_ id: String) {
        let wasPinned = labels.pinned.contains(id)
        labels.pinned.removeAll { $0 == id }
        if !wasPinned { labels.pinned.insert(id, at: 0) }
        if var entry = sessions[id] {
            entry.pinned = !wasPinned
            store(entry)
        }
    }
    public mutating func archive(_ id: String, at date: Date = .now) {
        guard sessions[id]?.pending.isEmpty == true else { return }
        labels.archived[id] = max(date, sessions[id]?.lastActivity ?? date)
        filtered.insert(id)
    }
    public mutating func restore(_ id: String, at date: Date = .now) {
        if let entry = sessions[id], !entry.phase.active && !entry.current.isAttention {
            if labels.retainedAt == nil { labels.retainedAt = [:] }
            labels.retainedAt?[id] = date
        }
        labels.archived.removeValue(forKey: id)
        if let entry = sessions[id], !isFiltered(entry) { filtered.remove(id) }
    }
    public mutating func expire(olderThan date: Date) {
        let expired = sessions.compactMap { id, s in
            s.lastActivity < date && !s.pinned && s.pending.isEmpty && !s.phase.active ? id : nil
        }
        for id in expired { discard(id) }
    }
}
