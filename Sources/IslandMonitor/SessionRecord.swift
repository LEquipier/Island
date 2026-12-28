import Foundation
import IslandCore

/// Reduces either a stream of transcript lines or a bounded database snapshot into one card.
/// The monitor intentionally never reads a tool's stdout or any reasoning block.
struct SessionRecord {
    var event: IslandEvent
    private(set) var files: [String] = []
    private var children: [String] = []
    private var contextLimit: Double?
    private var contextUsed: Double?
    private var turnID = ""
    var meter = OutputMeter()
    var goal = GoalProgress()

    init(agent: String, id: String, now: Date = .distantPast) {
        event = IslandEvent(agent: agent, sessionID: id, phase: .idle, timestamp: now, metadata: ["source": "log"])
    }

    mutating func setPhase(_ phase: IslandPhase, at time: Date?) {
        if event.metadata["compact"] != nil {
            event.metadata["compact"] = nil
            if event.tool == "Compact" { event.tool = "" }
        }
        if let time { event.timestamp = time }
        event.phase = phase
    }

    /// Mirror PreCompact/PostCompact without reading the generated summary into
    /// the card. Compaction is not a completed user turn or a new permission request.
    mutating func compaction(started: Bool, at time: Date?) {
        guard !event.isAttention, event.phase != .ended,
              started || event.phase.active else { return }
        setPhase(.working, at: time)
        event.tool = "Compact"
        event.command = ""
        event.metadata["compact"] = started ? "start" : "end"
    }

    mutating func newTurn(_ id: String, at time: Date?) {
        if turnID != id || id.isEmpty || !event.phase.active {
            meter.start(time)
            event.metadata["turnStartedAt"] = time.map { String($0.timeIntervalSince1970) }
            event.message = ""
            event.command = ""
            event.tool = ""
            event.questions = []
            event.metadata["plan"] = nil
            event.metadata["diff"] = nil
            event.metadata["tasks"] = nil
            files = []
            children = []
            turnID = id
        }
        event.metadata.put("turnID", id)
        setPhase(.working, at: time)
    }

    mutating func user(_ raw: String, at time: Date?, beginsTurn: Bool = true) {
        goal.command(raw, at: time)
        let text = MonitorText.prompt(raw)
        guard !text.isEmpty else { return }
        if beginsTurn { newTurn("", at: time) }
        event.prompt = text
        setPhase(.working, at: time)
    }

    mutating func assistant(_ raw: String, at time: Date?, finished: Bool) {
        if !raw.isEmpty { event.message = MonitorText.clean(raw) }
        setPhase(finished ? .completed : .working, at: time)
    }

    mutating func recordFile(_ path: String) {
        guard !path.isEmpty, !path.contains("\0"), path.utf8.count <= 2048, files.count < 80, !files.contains(path) else { return }
        files.append(path)
    }

    mutating func recordChild(_ id: String) {
        guard !id.isEmpty, id.utf8.count < 256, children.count < 64, !children.contains(id) else { return }
        children.append(id)
    }

    mutating func recordDiff(_ diff: String) {
        if !diff.isEmpty {
            event.metadata["diff"] = MonitorText.clean(diff, max: 24_576)
            for line in diff.split(separator: "\n").prefix(1200) {
                for prefix in ["*** Update File: ", "*** Add File: ", "*** Delete File: ", "*** Move to: ", "+++ b/"] where line.hasPrefix(prefix) {
                    recordFile(String(line.dropFirst(prefix.count)))
                }
            }
        }
    }

    mutating func tasks(_ array: [Object]) {
        let result = array.prefix(80).compactMap { item -> [String: String]? in
            let name = item.string("title", "content", "step", "description", "text", "task")
            guard !name.isEmpty else { return nil }
            let status: String
            switch item.string("status", "state").lowercased() {
            case "completed", "done", "success", "finished", "checked": status = "completed"
            case "running", "working", "inprogress", "in_progress", "in-progress", "active": status = "in_progress"
            case "cancelled", "canceled", "dropped", "deleted": status = "cancelled"
            default: status = "pending"
            }
            return ["title": MonitorText.clean(name, max: 360), "status": status]
        }
        if !result.isEmpty { event.metadata["tasks"] = MonitorJSON.encode(result) }
    }

    mutating func usage(_ object: Object, current: Object = [:], limit: Double? = nil) {
        if let value = object.number("input_tokens", "inputTokens", "input", "prompt_tokens", "promptTokenCount", "prompt") {
            event.metadata["inputTokens"] = MonitorTime.integer(value)
        }
        if let value = object.number("output_tokens", "outputTokens", "output", "completion_tokens", "candidatesTokenCount", "candidates") {
            event.metadata["outputTokens"] = MonitorTime.integer(value)
        }
        if let value = object.number("cached_input_tokens", "cache_read_input_tokens", "cacheRead", "cached") {
            event.metadata["cachedTokens"] = MonitorTime.integer(value)
        }
        if let value = object.number("reasoning_output_tokens", "reasoning_tokens", "thoughts", "reasoning") {
            event.metadata["reasoningTokens"] = MonitorTime.integer(value)
        }
        if let limit, limit > 0 { contextLimit = limit }
        let context = current.isEmpty ? object : current
        if let value = context.number("total_tokens", "totalTokens", "totalTokenCount", "total", "used") {
            contextUsed = value
        } else if let input = context.number("input_tokens", "inputTokens", "input", "prompt_tokens") {
            let cached = (context.number("cache_creation_input_tokens") ?? 0) + (context.number("cache_read_input_tokens") ?? 0)
            contextUsed = input + cached + (context.number("output_tokens", "outputTokens", "output") ?? 0)
        }
    }

    mutating func questions(_ array: [Object], at time: Date?) {
        let questions = array.prefix(12).enumerated().compactMap { index, question -> IslandQuestion? in
            let label = question.string("question", "prompt", "text", "title")
            guard !label.isEmpty else { return nil }
            var options = question.objects("options").prefix(24).compactMap { option -> IslandOption? in
                let name = option.string("label", "value", "title", "name")
                if name.isEmpty { return nil }
                return IslandOption(MonitorText.clean(name, max: 180), description: MonitorText.clean(option.string("description", "detail"), max: 540))
            }
            if let strings = question["options"] as? [String] {
                options = strings.prefix(24).map { IslandOption(MonitorText.clean($0, max: 180)) }
            }
            return IslandQuestion(id: question.string("id", "name").nonEmpty ?? String(index),
                                  header: MonitorText.clean(question.string("header", "title"), max: 160),
                                  question: MonitorText.clean(label, max: 1200), options: options,
                                  multiSelect: (question["multiSelect"] as? Bool) ?? false)
        }
        if !questions.isEmpty { event.questions = Array(questions) }
        setPhase(.question, at: time)
    }

    mutating func tool(_ name: String, input: Object, raw: String = "", at time: Date?) {
        let normalized = name.lowercased().replacingOccurrences(of: "-", with: "_")
        guard !normalized.isEmpty else { return }
        event.tool = MonitorText.clean(name, max: 150)
        event.command = ""
        setPhase(.working, at: time)
        if let parts = input["command"] as? [String] {
            event.command = MonitorText.clean(parts.joined(separator: " "), max: 1600)
        } else {
            event.command = MonitorText.clean(input.string("cmd", "command", "script", "description"), max: 1600)
        }
        let path = input.string("file_path", "filePath", "path", "target_file")
        if !path.isEmpty {
            if event.command.isEmpty { event.command = MonitorText.clean(path, max: 1024) }
            if ["edit", "write", "file_edit", "write_file", "edit_file", "multiedit", "notebookedit", "replace", "create_file", "str_replace_editor"].contains(normalized) {
                recordFile(path)
                let before = input.string("old_string", "oldText", "oldString")
                let after = input.string("new_string", "newText", "newString")
                if !before.isEmpty || !after.isEmpty {
                    let removed = before.clipped(8_192).replacingOccurrences(of: "\n", with: "\n-")
                    let added = after.clipped(8_192).replacingOccurrences(of: "\n", with: "\n+")
                    recordDiff("--- \(path)\n+++ \(path)\n-\(removed)\n+\(added)")
                }
            }
        }
        switch normalized {
        case "apply_patch", "applypatch", "patch":
            recordDiff(input.string("patch", "input", "diff").nonEmpty ?? raw)
        case "todowrite", "todo_write", "update_plan", "updateplan", "write_todos", "todo":
            for key in ["plan", "todos", "tasks", "items"] where !input.objects(key).isEmpty {
                tasks(input.objects(key))
            }
        case "askuserquestion", "ask_user", "ask_user_question", "request_user_input", "request_user_input_async", "question":
            questions(input.objects("questions").isEmpty ? [input] : input.objects("questions"), at: time)
        case "exitplanmode", "exit_plan_mode", "submit_plan":
            event.metadata.put("plan", MonitorText.clean(input.string("plan", "text", "content"), max: 24_576))
            setPhase(.plan, at: time)
        case "create_goal", "set_goal", "creategoal": goal.consume(input,state:"active",at:time)
        case "update_goal", "updategoal": goal.consume(input,at:time)
        case "clear_goal", "delete_goal": goal.consume([:],state:"cleared",at:time)
        case "task", "agent", "spawn_agent":
            recordChild(input.string("agent_id", "agentId", "task_name"))
        default: break
        }
    }

    mutating func finishTool(at time: Date?) {
        if event.phase.interactive || event.phase == .waiting {
            event.questions = []
        }
        event.tool = ""
        event.command = ""
        setPhase(.working, at: time)
    }

    mutating func title(_ title: String) {
        if !title.isEmpty { event.title = MonitorText.clean(title, max: 240) }
    }

    mutating func origin(_ name: String) {
        let normalized = name.lowercased()
        if normalized.contains("orca") {
            host("Orca", "com.stablyai.orca")
        } else if normalized.contains("codex_desktop") || normalized.contains("codex app") || normalized.contains("codexdesktop") {
            host("Codex", "com.openai.codex")
        } else if normalized.contains("cursor") {
            host("Cursor", "com.todesktop.230313mzl4w4u92")
        } else if normalized.contains("vscode") || normalized.contains("visual studio") {
            host("Visual Studio Code", "com.microsoft.VSCode")
        } else if normalized.contains("claude_desktop") || normalized.contains("claude-desktop") {
            host("Claude", "com.anthropic.claudefordesktop")
        }
    }

    mutating func host(_ name: String, _ identifier: String) {
        event.metadata["host"] = name
        event.metadata["hostBundleID"] = identifier
    }

    func snapshot(modified: Date) -> IslandEvent? {
        guard !event.sessionID.isEmpty, !event.agent.isEmpty,
              event.timestamp > .distantPast || !event.prompt.isEmpty || !event.message.isEmpty || !event.title.isEmpty || event.phase != .idle
        else { return nil }
        var result = event
        if result.timestamp == .distantPast { result.timestamp = modified }
        if !files.isEmpty { result.metadata["files"] = MonitorJSON.encode(files) }
        if !children.isEmpty { result.metadata["children"] = MonitorJSON.encode(children) }
        if let limit = contextLimit {
            result.metadata["contextWindow"] = MonitorTime.integer(limit)
            if let used = contextUsed { result.metadata["contextPercent"] = MonitorTime.integer(min(100, 100 * used / limit)) }
        }
        if let used = contextUsed { result.metadata["contextTokens"] = MonitorTime.integer(used) }
        meter.annotate(&result.metadata)
        goal.annotate(&result.metadata)
        if !result.phase.interactive { result.questions = [] }
        if result.phase.finished {
            result.tool = ""
            result.command = ""
        }
        if result.phase.interactive { result.metadata["readOnly"] = "true" }
        return result
    }
}
