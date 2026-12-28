import Foundation
import IslandCore

/// Restrict discovery to known session locations. No generic Electron profile, cookie,
/// account, settings or storage database is read to discover a desktop conversation.
enum DesktopSource {
    static let applicationNames: [String: [String]] = [
        "WorkBuddy": ["WorkBuddy"],
        "WorkBuddy AI": ["WorkBuddy AI", "WorkBuddyAI"],
        "QoderWork": ["QoderWork", "QoderWork CN"],
        "Kimi Code": ["Kimi Code", "KimiCode"],
        "QwenWork": ["QwenWork", "Qwen Work", "QwenWorkCN", "千问办公", "QoderWork"],
        "千问办公": ["QwenWorkCN", "千问办公", "QwenWork", "QoderWork CN"],
        "Doubao Work": ["DoubaoWork", "Doubao Work", "豆包工作"],
        "Doubao": ["Doubao", "豆包"],
        "Trae": ["Trae", "TRAE"],
        "Trae CN": ["Trae CN", "TRAE CN"],
        "Windsurf": ["Windsurf", "Devin"],
        "MiMoCode": ["MiMoCode", "MiMo Code"],
        "DeepSeek Harness": ["DeepSeek Harness"],
        "Rex": ["Rex"]
    ]

    static func installedID(_ host: String) -> String? {
        guard let entries = applicationNames.first(where: { $0.key.caseInsensitiveCompare(host) == .orderedSame })?.value else { return nil }
        for root in [URL(fileURLWithPath: "/Applications"), FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")] {
            for name in entries {
                let app = root.appendingPathComponent(name + ".app")
                if let id = Bundle(url: app)?.bundleIdentifier, JumpRule.validBundle(id) { return id }
            }
        }
        return nil
    }

    static func label(_ event: inout IslandEvent, host: String) {
        event.metadata["host"] = host
        if let installed = installedID(host) { event.metadata["hostBundleID"] = installed }
        else if host == "Kimi Code" { event.metadata["hostBundleID"] = "com.kimi.code.desktop" }
        else if host == "Trae CN" { event.metadata["hostBundleID"] = "cn.trae.app" }
        else if host == "Trae" { event.metadata["hostBundleID"] = "com.trae.app" }
        else if host == "WorkBuddy" { event.metadata["hostBundleID"] = "com.tencent.workbuddy.mac" }
        else if host == "WorkBuddy AI" { event.metadata["hostBundleID"] = "com.workbuddy.workbuddy-ai" }
        else if host == "Windsurf" { event.metadata["hostBundleID"] = "com.exafunction.windsurf" }
        if event.agent == "doubaowork" { event.metadata["displayName"] = "Doubao Work" }
        if event.agent == "qwenwork" { event.metadata["displayName"] = "QwenWork" }
    }

    static func transcriptHost(_ file: TranscriptFile) -> String? {
        let path = file.url.path
        switch file.agent {
        case "workbuddy": return path.contains("/.workbuddy-ai/") ? "WorkBuddy AI" : "WorkBuddy"
        case "qoderwork": return "QoderWork"
        case "qwenwork": return path.contains(".qwenworkcn/") || path.contains(".qoderworkcn/") ? "千问办公" : "QwenWork"
        case "doubaowork": return path.contains("/.doubao/") ? "Doubao" : "Doubao Work"
        case "trae":
            if path.contains("/cli/sessions/") { return nil }
            return path.contains("/.trae-cn/") ? "Trae CN" : "Trae"
        case "windsurf": return "Windsurf"
        case "kimicode":
            if path.contains("/server/events/") { return "Kimi Code" }
            return nil
        default: return nil
        }
    }
}

extension TranscriptFile {
    /// The waiting marker has its own lifetime independent of the desktop index.
    func waitingMarker(cliID: String) -> Date? {
        let root = url.deletingLastPathComponent().appendingPathComponent("waiting-input")
        let names = id == cliID ? [id] : [id, cliID]
        return names.compactMap { name -> Date? in
            guard name.matches(#"^[a-zA-Z0-9_-]{4,160}$"#),
                  let stamp = FileStamp(root.appendingPathComponent(name + ".json")),
                  stamp.owner == getuid() else { return nil }
            return stamp.modified
        }.max()
    }
}

extension SessionRecord {
    /// Claude Code transcripts use the CLI UUID. The local desktop index uses a
    /// separate local_* identifier. Match exactly so the two sources land on one card.
    mutating func claudeDesktop(_ info: Object, file: TranscriptFile, modified: Date, marker: Date?) {
        let desktop = info.string("sessionId", "id").nonEmpty ?? file.id
        guard desktop == file.id, desktop.hasPrefix("local_") else { return }
        let mode = file.url.path.contains("/claude-code-sessions/") ? "code" : "cowork"
        let cliID = info.string("cliSessionId", "lastAssistantCliSessionId")
        event.sessionID = cliID.nonEmpty ?? desktop
        host("Claude", JumpHost.claude)
        event.metadata["claudeMode"] = mode
        event.metadata["desktop_session_id"] = desktop
        event.metadata["desktopIndex"] = "true"
        event.metadata.put("effort", info.string("effort"))
        event.metadata.put("desktopBridgeID", info.string("bridgeSessionId", "bridge_session_id"))
        event.metadata.put("conversationID", info.string("conversationId"))
        event.cwd = info.string("cwd", "originCwd", "workingDirectory")
        if event.cwd.isEmpty, let folders = info["userSelectedFolders"] as? [String] {
            event.cwd = folders.first(where: { $0.hasPrefix("/") }) ?? ""
        }
        event.model = info.string("model", "modelId")
        title(info.string("title", "name"))
        if let parent = info["parentSessionId"] as? String { event.metadata.put("parentID", parent) }
        let activity = MonitorTime.parse(info["lastActivityAt"] ?? info["updatedAt"] ?? info["createdAt"]) ?? modified
        if info["isArchived"] as? Bool == true || info["isDeleted"] as? Bool == true {
            setPhase(.ended, at: modified)
            return
        }
        let waiting = marker.flatMap { $0 >= activity.addingTimeInterval(-2) ? $0 : nil }
        let status = info.string("status", "state").lowercased()
        let sent = MonitorTime.parse(info["latestUserFrameAt"])
        let completed = MonitorTime.parse(info["lastTurnEdgeAt"])
        if waiting != nil || ["waiting", "awaiting_user", "awaiting_input", "waiting_input"].contains(status) {
            setPhase(.waiting, at: max(activity, max(modified, waiting ?? .distantPast)))
        } else if info["interruptedByQuitAt"] != nil || info["lastTurnCutShort"] as? Bool == true {
            setPhase(.idle, at: activity)
        } else if status == "failed" || status == "error" { setPhase(.failed, at: activity) }
        else if status == "running" || status == "working" || (sent != nil && (sent ?? .distantPast) > (completed ?? .distantPast)) {
            setPhase(.working, at: activity)
        } else if (info.number("completedTurns") ?? 0) > 0 || status == "completed" || status == "done" {
            setPhase(.completed, at: activity)
        } else { setPhase(.idle, at: activity) }
    }

    mutating func desktopMessage(_ row: Object, time: Date?) {
        let nested = row.object("message")
        let role = row.string("role").nonEmpty ?? nested.string("role")
        let type = row.string("type", "kind")
        if !row.string("sessionId", "session_id", "conversationId").isEmpty && event.metadata["parentID"] == nil && event.agent != "doubaowork" {
            event.sessionID = row.string("sessionId", "session_id", "conversationId")
        }
        if !row.string("cwd", "workingDirectory", "workspacePath").isEmpty { event.cwd = row.string("cwd", "workingDirectory", "workspacePath") }
        event.metadata.put("branch", row.string("gitBranch", "git_branch"))
        let model = row.object("providerData").string("requestModelName", "model").nonEmpty
            ?? nested.string("model").nonEmpty ?? row.string("model", "modelName")
        if !model.isEmpty { event.model = model }
        let userText = MonitorJSON.text(row["content"] ?? nested["content"] ?? row["text"] ?? row["prompt"])
        if type == "ai-title" || type == "custom-title" || type == "session-meta" || type == "session_meta" {
            title(row.string("aiTitle", "customTitle", "title"))
            if event.metadata["parentID"] == nil { event.metadata.put("parentID", row.string("parentSessionId", "parent_session_id")) }
            return
        }
        switch type {
        case "function_call", "tool_call", "tool_use":
            let args = row["arguments"] as? Object ?? row["args"] as? Object ?? row["input"] as? Object ?? MonitorJSON.object(row.string("arguments"))
            tool(row.string("name", "toolName"), input: args, at: time)
        case "function_call_result", "tool_result", "tool_response": finishTool(at: time)
        case "approval_request", "permission_request", "approval.requested": setPhase(.approval, at: time)
        case "error", "turn.failed": setPhase(.failed, at: time)
        case "turn.completed", "turn.complete", "finished", "done": setPhase(.completed, at: time)
        case "task.started": newTurn(row.string("turnId"), at: time)
        case "reasoning", "file-history-snapshot", "tool_output", "debug": break
        default:
            if role == "user" || type == "user" {
                if userText.hasPrefix("<teammate-message>") || userText.hasPrefix("<teammate-message ") { return }
                var text = userText
                while text.hasPrefix("<system-reminder>"), let closing = text.range(of: "</system-reminder>") {
                    text = String(text[closing.upperBound...]).trimmed
                }
                if !text.isEmpty { user(text, at: time) }
                for block in nested.objects("content") where block.string("type") == "tool_result" { finishTool(at: time) }
            } else if role == "assistant" || type == "assistant" {
                let usage = row["usage"] as? Object ?? nested["usage"] as? Object ?? row.object("providerData").object("usage")
                noteUsage(usage,time:time,id:row.string("id").nonEmpty ?? nested.string("id"))
                let status = row.string("status").nonEmpty ?? nested.string("stop_reason")
                let calls = row.objects("tool_calls") + nested.objects("tool_calls")
                let completed = !["incomplete","in_progress","pending","running","tool_use","tool_calls"].contains(status)
                if !userText.isEmpty { assistant(userText,at:time,finished:completed && calls.isEmpty) }
                for call in calls {
                    let core = call["function"] as? Object ?? call
                    let data = core["arguments"] as? Object ?? MonitorJSON.object(core.string("arguments"))
                    tool(core.string("name"), input: data, at: time)
                }
                for block in nested.objects("content") where block.string("type") == "tool_use" {
                    tool(block.string("name"),input:block.object("input"),at:time)
                }
            } else if role == "tool" { finishTool(at:time) }
        }
    }

    mutating func consumeWindsurf(_ row: Object, time: Date?) {
        let type = row.string("type")
        let details = row.object(type)
        if let id = row.string("trajectory_id").nonEmpty { event.sessionID = id }
        let status = row.string("status").lowercased()
        if !row.string("cwd", "workspace_root").isEmpty { event.cwd = row.string("cwd", "workspace_root") }
        switch type {
        case "user_input": user(details.string("user_response", "text"), at:time)
        case "planner_response":
            assistant(details.string("response", "text"),at:time,finished:["done","completed"].contains(status))
        case "code_action", "write_file":
            let path = details.string("path", "file_path")
            recordFile(path)
            tool("Edit",input:["path":path],at:time)
        case "run_command", "command": tool("Bash", input:details, at:time)
        case "tool_call": tool(details.string("name"),input:details.object("arguments"),at:time)
        case "error": setPhase(.failed,at:time)
        default: break
        }
        if ["failed","error"].contains(status) { setPhase(.failed, at:time) }
        if ["awaiting_approval","waiting_for_approval"].contains(status) { setPhase(.approval,at:time) }
    }

    mutating func consumeKimi(_ row: Object, time: Date?) {
        let message = row.object("message")
        let wrapped = row.string("type") == "context.append_loop_event" ? row.object("event") : row
        let old = wrapped.string("type").isEmpty && !message.string("type").isEmpty
        let type = old ? message.string("type") : wrapped.string("type")
        let body = old ? message.object("payload") : (wrapped["payload"] as? Object ?? wrapped)
        if !body.string("model", "modelId").isEmpty { event.model = body.string("model", "modelId") }
        switch type {
        case "TurnBegin", "SteerInput", "turn.prompt", "prompt.submitted":
            let text = MonitorJSON.text(body["user_input"] ?? body["input"] ?? body["prompt"])
            if text != event.prompt || !event.phase.active { user(text,at:time) }
        case "turn.started", "step.begin", "StepBegin", "llm.request":
            if !event.phase.active { newTurn(body.string("turnId","turn_id"),at:time) }
            else { setPhase(.working,at:time) }
            usage([:],limit:body.number("contextWindow","maxContextTokens"))
        case "context.append_message", "message":
            let data = body["message"] as? Object ?? body
            let text = MonitorJSON.text(data["content"])
            if data.string("role") == "user", !text.isEmpty, text != event.prompt || !event.phase.active { user(text,at:time) }
            if data.string("role") == "assistant", !text.isEmpty {
                assistant(text,at:time,finished:data.objects("toolCalls").isEmpty && data.objects("tool_calls").isEmpty)
            }
        case "ContentPart", "content.part":
            let part = body["part"] as? Object ?? body
            guard part.string("type") == "text" else { return }
            let delta = part.string("text")
            if !delta.isEmpty {
                let prior = event.phase.active ? event.message : ""
                assistant(prior + delta.clipped(4096),at:time,finished:false)
            }
        case "ToolCall", "ToolCallRequest", "tool.call", "tool.started":
            let fn = body["function"] as? Object ?? body
            let input = fn["args"] as? Object ?? fn["arguments"] as? Object ?? MonitorJSON.object(fn.string("arguments"))
            tool(fn.string("name","tool_name"),input:input,at:time)
        case "ApprovalRequest", "approval.requested":
            tool(body.string("tool_name","name"),input:body.object("arguments"),at:time)
            setPhase(.approval,at:time)
        case "QuestionRequest", "question.requested": questions(body.objects("questions"),at:time)
        case "ToolResult", "tool.result", "ApprovalRequestResolved", "approval.resolved", "question.resolved":
            finishTool(at:time)
        case "StatusUpdate", "usage.record":
            let counts = body["usage"] as? Object ?? body.object("token_usage")
            let input = (counts.number("inputOther","input_other","input") ?? 0) + (counts.number("inputCacheRead","input_cache_read") ?? 0) +
                (counts.number("inputCacheCreation","input_cache_creation") ?? 0)
            var values: Object = ["input":input,"output":counts.number("output") ?? 0]
            values["context_usage"] = body["context_usage"] ?? body["contextUsage"]
            values["contextWindow"] = body["contextWindow"] ?? body["context_window"]
            noteUsage(values,time:time,id:body.string("message_id","messageId"),turn:body.string("usageScope") == "turn")
        case "prompt.completed", "TurnEnd", "turn.ended", "turn.end":
            let status = body.string("status", "reason").lowercased()
            if ["error","failed"].contains(status) { setPhase(.failed,at:time) }
            else if ["cancelled","interrupted","aborted"].contains(status) { setPhase(.idle,at:time) }
            else { setPhase(.completed,at:time) }
        case "session.meta.updated", "session.created":
            title(body.string("title"))
            if !body.string("workDir","cwd").isEmpty { event.cwd = body.string("workDir","cwd") }
        case "StepInterrupted", "turn.cancelled": setPhase(.idle,at:time)
        case "session.deleted", "session.removed": setPhase(.ended,at:time)
        default:
            if !row.string("role").isEmpty { desktopMessage(row,time:time) }
        }
    }
}
