import Foundation
import IslandCore

extension SessionRecord {
    mutating func consume(_ row: Object, defaultDate: Date?) {
        let time = MonitorTime.parse(row["timestamp"] ?? row["time"] ?? row["createdAt"]) ?? defaultDate
        if noteGoal(row,time:time) { return }
        switch event.agent {
        case "codex": consumeCodex(row, time)
        case "claude", "zcode", "droid", "qoder": consumeClaude(row, time)
        case "codebuddy", "workbuddy", "doubaowork", "qwenwork", "qoderwork", "mimocode":
            desktopMessage(row, time:time)
        case "kimi", "kimicode": consumeKimi(row, time:time)
        case "windsurf": consumeWindsurf(row,time:time)
        case "trae":
            if ["session_meta","response_item","event_msg","turn_context","token_usage_record"].contains(row.string("type")) {
                consumeCodex(row,time)
            } else if !row.string("intent","summary").isEmpty {
                // An exported memory snippet is a title hint, not an active turn.
                if event.title.isEmpty { title(row.string("intent","summary")) }
                if !row.string("cwd","workspacePath").isEmpty { event.cwd = row.string("cwd","workspacePath") }
                event.metadata["memorySummary"] = "true"
                setPhase(.idle,at:time)
            } else { desktopMessage(row,time:time) }
        case "dsh": consumeDSH(row, time)
        case "cursor": consumeCursor(row, time)
        case "copilot": consumeCopilot(row, time)
        case "gemini", "qwen": consumeGemini(row, time)
        case "pi", "ohmypi", "openclaw": consumePi(row, time)
        case "hermes": consumeHermes(row, time)
        default: consumeMessage(row, time)
        }
    }

    private mutating func consumeCodex(_ row: Object, _ time: Date?) {
        // Some exported logs retain app-server notifications as JSON-RPC. Accept
        // only passive updates for the current thread and never consume requests.
        if let method = row["method"] as? String {
            let params = row.object("params")
            guard row["id"] == nil, params.string("threadId") == event.sessionID else { return }
            switch method {
            case "thread/goal/updated":
                let state = params.object("goal")
                guard !state.isEmpty, state.string("threadId") == event.sessionID else { return }
                goal.consume(state, at: time)
            case "thread/goal/cleared":
                goal.consume([:], state: "cleared", at: time)
            case "item/started", "item/completed":
                guard params.object("item").string("type") == "contextCompaction",
                      event.metadata["turnID"].map({ $0 == params.string("turnId") }) ?? true else { return }
                compaction(started: method == "item/started", at: time)
            default: break
            }
            return
        }
        let payload = row.object("payload")
        let type = payload.string("type")
        switch row.string("type") {
        case "session_meta":
            let id = payload.string("id", "session_id", "thread_id")
            // A fork declares itself first, then replays one or more parent headers.
            // Never replace its identity with a later inherited thread id.
            if let declared = event.metadata["declaredID"], declared != id { return }
            if !id.isEmpty { event.sessionID = id }
            event.metadata["declaredID"] = event.sessionID
            event.cwd = payload.string("cwd")
            event.metadata.put("branch", payload.object("git").string("branch"))
            event.metadata.put("parentID", payload.string("parent_thread_id", "forked_from_id"))
            event.metadata.put("agentNickname", payload.string("agent_nickname"))
            let subagent = payload.object("source").object("subagent")
            for role in ["review", "memory_consolidation", "memory_writer", "suggestions", "git_helper"] where subagent[role] != nil || payload.string("agent_role") == role || payload.object("source").string("subagent") == role {
                event.metadata["role"] = role
            }
            let spawn = subagent.object("thread_spawn")
            event.metadata.put("parentID", spawn.string("parent_thread_id"))
            event.metadata.put("agentNickname", spawn.string("agent_nickname"))
            if let window = payload.number("context_window") { usage([:], limit: window) }
            if !payload.string("model").isEmpty { event.model = payload.string("model") }
            origin(payload.string("originator", "source"))
        case "turn_context":
            if !payload.string("cwd").isEmpty { event.cwd = payload.string("cwd") }
            if !payload.string("model").isEmpty { event.model = payload.string("model") }
            event.metadata.put("effort", payload.string("effort"))
        case "compacted":
            compaction(started: false, at: time)
        case "event_msg":
            if noteGoal(payload,time:time) { return }
            switch type {
            case "context_compaction_started":
                compaction(started: true, at: time)
            case "context_compacted", "context_compaction_completed":
                compaction(started: false, at: time)
            case "item_started", "item_completed":
                let kind = payload.object("item").string("type").lowercased()
                if kind == "contextcompaction" || kind == "context_compaction" {
                    compaction(started: type == "item_started", at: time)
                }
            case "task_started", "turn_started":
                newTurn(payload.string("turn_id"), at: time)
                if let limit = payload.number("model_context_window") { usage([:], limit: limit) }
            case "user_message":
                user(payload.string("message", "text"), at: time, beginsTurn: !event.phase.active)
            case "agent_message":
                assistant(payload.string("message", "text"), at: time, finished: payload.string("phase") == "final_answer")
            case "task_complete", "turn_complete", "turn_completed":
                assistant(payload.string("last_agent_message", "last_assistant_message"), at: time, finished: true)
            case "turn_aborted", "task_aborted", "turn_interrupted":
                setPhase(.idle, at: time)
                event.command = ""
                event.tool = ""
            case "error", "turn_failed", "task_failed":
                if type == "error" && (payload["willRetry"] as? Bool == true || payload["will_retry"] as? Bool == true) { break }
                let message = payload.string("message", "error").nonEmpty ?? payload.object("error").string("message")
                event.message = MonitorText.clean(message, max: 1000)
                setPhase(.failed, at: time)
            case "token_count":
                let info = payload.object("info")
                let latest = info.object("last_token_usage")
                let total = info.object("total_token_usage")
                usage(total, current: latest, limit: info.number("model_context_window"))
                meter.consume(latest,time:time)
                meter.consume(total,time:time,thread:true)
                let limits = payload.object("rate_limits")
                for range in ["primary", "secondary"] {
                    let window = limits.object(range)
                    if let used = window.number("used_percent") { event.metadata[range + "UsedPercent"] = MonitorTime.integer(used) }
                    if let reset = window.number("resets_at") { event.metadata[range + "ResetAt"] = MonitorTime.integer(reset) }
                }
            case "exec_command_begin":
                tool("Bash", input: payload, at: time)
            case "exec_command_end", "patch_apply_end", "mcp_tool_call_end", "tool_call_end":
                finishTool(at: time)
            case "exec_approval_request", "apply_patch_approval_request", "approval_request":
                tool(payload.string("tool_name").nonEmpty ?? (type.contains("patch") ? "apply_patch" : "Bash"), input: payload, at: time)
                setPhase(.approval, at: time)
            case "request_user_input", "user_input_requested":
                questions(payload.objects("questions"), at: time)
            case "plan_update", "turn_plan_updated":
                tasks(payload.objects("plan"))
            case "turn_diff", "turn_diff_updated":
                recordDiff(payload.string("unified_diff", "diff"))
            case "patch_apply_begin":
                for path in payload.object("changes").keys.sorted() { recordFile(path) }
                tool("apply_patch", input: payload, at: time)
            case "collab_agent_spawn_end", "agent_spawned":
                recordChild(payload.string("new_agent_id", "agent_id", "thread_id"))
            case "shutdown_complete", "session_closed": setPhase(.ended, at: time)
            default: break
            }
        case "response_item":
            switch type {
            case "message", "agent_message":
                let text = MonitorJSON.text(payload["content"] ?? payload["message"] ?? payload["text"])
                if payload.string("role") == "user" {
                    user(text, at: time, beginsTurn: !event.phase.active)
                } else if payload.string("role") == "assistant" || type == "agent_message" {
                    guard !text.isEmpty else { break }
                    assistant(text, at: time, finished: payload.string("phase") == "final_answer")
                }
            case "function_call", "custom_tool_call", "tool_call":
                let raw = payload.string("arguments", "input")
                let input = payload["arguments"] as? Object ?? payload["input"] as? Object ?? MonitorJSON.object(raw)
                tool(payload.string("name", "tool_name"), input: input, raw: raw, at: time)
            case "function_call_output", "custom_tool_call_output", "tool_result":
                finishTool(at: time)
            case "web_search_call": tool("WebSearch", input: [:], at: time)
            default: break
            }
        case "token_usage_record":
            let current = payload["usage"] as? Object ?? payload.object("last_token_usage")
            let total = payload["thread_token_usage"] as? Object ?? payload.object("total_token_usage")
            usage(total.isEmpty ? current : total, current: current, limit: payload.number("model_context_window"))
            if !payload.string("model").isEmpty { event.model = payload.string("model") }
            if let turn = payload["turn_token_usage"] as? Object { meter.consume(turn,time:time,turn:true) }
            else { meter.consume(current,time:time,messageID:payload.string("response_id")) }
            meter.consume(total,time:time,thread:true)
        default: break
        }
    }

    private mutating func consumeClaude(_ row: Object, _ time: Date?) {
        if !row.string("sessionId", "session_id").isEmpty, event.metadata["parentID"] == nil {
            event.sessionID = row.string("sessionId", "session_id")
        }
        if !row.string("cwd").isEmpty { event.cwd = row.string("cwd") }
        if !row.string("entrypoint").isEmpty { origin(row.string("entrypoint")) }
        event.metadata.put("branch", row.string("gitBranch"))
        if row["isSidechain"] as? Bool == true, !row.string("agentId").isEmpty {
            event.metadata.put("parentID", row.string("sessionId"))
            event.sessionID = row.string("agentId")
        }
        switch row.string("type") {
        case "custom-title": title(row.string("customTitle", "title"))
        case "ai-title":
            if event.title.isEmpty { title(row.string("aiTitle")) }
        case "last-prompt":
            if event.prompt.isEmpty { event.prompt = MonitorText.prompt(row.string("lastPrompt")) }
        case "user", "assistant":
            let message = row.object("message")
            let blocks = message.objects("content")
            if row.string("type") == "user" {
                guard row["isCompactSummary"] as? Bool != true else { return }
                if blocks.contains(where: { $0.string("type") == "tool_result" }) {
                    finishTool(at: time)
                } else if row["isMeta"] as? Bool != true {
                    user(MonitorJSON.text(message["content"]), at: time)
                }
            } else {
                let model = message.string("model")
                if !model.isEmpty && model != "<synthetic>" { event.model = model }
                noteUsage(message.object("usage"),time:time,id:message.string("id").nonEmpty ?? row.string("requestId"))
                if let size = message.object("diagnostics").number("context_window", "contextWindow") { usage([:], limit: size) }
                let stop = message.string("stop_reason", "stopReason")
                let text = MonitorJSON.text(message["content"])
                let tools = blocks.filter { ["tool_use", "server_tool_use"].contains($0.string("type")) }
                if !text.isEmpty {
                    assistant(text, at: time, finished: tools.isEmpty && ["end_turn", "stop_sequence", "stop", "max_tokens"].contains(stop))
                }
                for block in tools {
                    tool(block.string("name"), input: block.object("input"), at: time)
                }
                if row["isApiErrorMessage"] as? Bool == true || !row.string("error").isEmpty { setPhase(.failed, at: time) }
            }
        case "system":
            if row.string("subtype").hasPrefix("goal") {
                var payload = row
                payload["type"] = row.string("subtype")
                _ = noteGoal(payload,time:time)
            }
            switch row.string("subtype") {
            case "status" where row.string("status") == "compacting":
                compaction(started: true, at: time)
            case "status" where row["status"] is NSNull && event.metadata["compact"] == "start", "compact_boundary":
                compaction(started: false, at: time)
            case "turn_duration", "turn_complete": setPhase(.completed, at: time)
            case "stop_hook_summary":
                if row["preventedContinuation"] as? Bool != true && !event.phase.interactive && !event.message.isEmpty {
                    setPhase(.completed, at: time)
                }
            case "api_error": if row["retryInMs"] == nil { setPhase(.failed, at: time) }
            case "local_command": setPhase(.idle, at: time)
            default: break
            }
        case "result":
            event.message = MonitorText.clean(row.string("result"))
            setPhase(row["is_error"] as? Bool == true ? .failed : .completed, at: time)
        case "permission_request": setPhase(.approval, at: time)
        case "session_end": setPhase(.ended, at: time)
        case "cost-state":
            if let cost = row.number("totalCostUSD") { event.metadata["costUSD"] = String(cost) }
            var modelUsage = row.object("modelUsage")[event.model] as? Object
            if let entries = row["modelUsage"] as? [[Any]] {
                for entry in entries where entry.count == 2 && (entry.first as? String) == event.model { modelUsage = entry[1] as? Object }
            }
            if let window = modelUsage?.number("contextWindow", "context_window") { usage([:], limit:window) }
        default: break
        }
    }

    private mutating func consumeDSH(_ row: Object, _ time: Date?) {
        let data = row.object("data")
        switch row.string("type") {
        case "session":
            if !row.string("id").isEmpty { event.sessionID = row.string("id") }
            event.cwd = row.string("cwd")
            event.metadata.put("parentID", row.string("parentSessionId"))
        case "session/title": title(data.string("title"))
        case "model/selection", "request/context":
            if !data.string("model").isEmpty { event.model = data.string("model") }
            usage([:], limit: data.number("contextWindow"))
        case "turn/start": newTurn(data.number("turn").map(MonitorTime.integer) ?? "",at:time)
        case "step/start": setPhase(.working, at: time)
        case "todo/update", "todos/updated", "todo/list": tasks(data.objects("todos"))
        case "user/message":
            let origin = data.object("source").string("kind")
            if ["user", "human", "input", ""].contains(origin) {
                user(MonitorJSON.text(data["content"]), at: time)
            }
        case "assistant/message":
            noteUsage(data.object("usage"), time:time, id:data.object("message").string("id"))
            assistant(MonitorJSON.text(data.object("message")["content"]), at: time, finished: false)
        case "tool/call":
            tool(data.string("name"), input: data["arguments"] as? Object ?? MonitorJSON.object(data.string("arguments")), at: time)
        case "tool/result": finishTool(at: time)
        case "approval/requested", "approval/request", "approval/pending": setPhase(.approval, at: time)
        case "user/question", "question/request": questions(data.objects("questions"), at: time)
        case "turn/end":
            let reason = data.object("reason").string("kind").lowercased()
            if ["cancelled", "interrupted", "aborted"].contains(reason) { setPhase(.idle, at: time) }
            else { setPhase(["failed", "failure", "error"].contains(reason) ? .failed : .completed, at: time) }
        case "session/end": setPhase(.ended, at: time)
        default: break
        }
    }

    private mutating func consumeCursor(_ row: Object, _ time: Date?) {
        host("Cursor", JumpHost.cursor)
        // Only the desktop agent-transcripts catalog calls this reducer.
        if UUID(uuidString: event.sessionID) != nil { event.metadata["cursorAgentID"] = event.sessionID }
        let message = row.object("message")
        let text = MonitorJSON.text(message["content"] ?? row["content"])
        switch row.string("role") {
        case "user", "human": user(text, at: time)
        case "assistant": if !text.isEmpty { assistant(text, at: time, finished: true) }
        default: break
        }
    }

    private mutating func consumeCopilot(_ row: Object, _ time: Date?) {
        let data = row.object("data")
        switch row.string("type") {
        case "session.start":
            if !data.string("sessionId").isEmpty { event.sessionID = data.string("sessionId") }
            event.cwd = data.object("context").string("cwd")
            event.metadata.put("branch", data.object("context").string("branch"))
            event.model = data.string("selectedModel", "model")
        case "session.model_change": event.model = data.string("newModel", "model")
        case "session.title_changed", "session.title_change": title(data.string("title", "newTitle"))
        case "user.message": user(MonitorJSON.text(data["content"]), at: time)
        case "assistant.turn_start": setPhase(.working, at: time)
        case "assistant.message":
            assistant(MonitorJSON.text(data["content"]), at: time, finished: false)
            for call in data.objects("toolRequests") {
                tool(call.string("name"), input: call.object("arguments"), at: time)
            }
        case "tool.execution_start": tool(data.string("toolName", "name"), input: data.object("arguments"), at: time)
        case "tool.execution_complete": finishTool(at: time)
        case "assistant.usage": noteUsage(data,time:time,id:data.string("messageId"))
        case "permission.requested", "permission.request": setPhase(.approval, at: time)
        case "assistant.turn_end", "session.idle": setPhase(.completed, at: time)
        case "session.error": setPhase(.failed, at: time)
        case "session.shutdown": setPhase(.ended, at: time)
        default: break
        }
    }

    private mutating func consumeGemini(_ row: Object, _ time: Date?) {
        if !row.string("sessionId", "session_id").isEmpty { event.sessionID = row.string("sessionId", "session_id") }
        if !row.string("cwd", "projectPath").isEmpty { event.cwd = row.string("cwd", "projectPath") }
        if !row.string("summary", "title").isEmpty { title(row.string("summary", "title")) }
        if !row.string("model").isEmpty { event.model = row.string("model") }
        let text = MonitorJSON.text(row["content"] ?? row["message"])
        switch row.string("type", "role") {
        case "user", "human": user(text, at: time)
        case "gemini", "qwen", "assistant", "model":
            noteUsage(row.object("tokens"),time:time,id:row.string("id"))
            let calls = row.objects("toolCalls")
            if !text.isEmpty { assistant(text, at: time, finished: calls.isEmpty) }
            for call in calls {
                tool(call.string("name", "displayName"), input: call.object("args"), at: time)
                switch call.string("status") {
                case "awaiting_approval", "awaiting_confirmation", "awaiting_approval_confirmation": setPhase(.approval, at: time)
                case "success", "cancelled", "error": finishTool(at: time)
                default: break
                }
            }
        case "error": setPhase(.failed, at: time)
        case "finished", "done": setPhase(.completed, at: time)
        default: break
        }
    }

    private mutating func consumePi(_ row: Object, _ time: Date?) {
        switch row.string("type") {
        case "session":
            if !row.string("id").isEmpty { event.sessionID = row.string("id") }
            event.cwd = row.string("cwd")
        case "model_change": event.model = row.string("modelId", "model")
        case "session_info": title(row.string("name", "title"))
        case "message": consumeMessage(row.object("message"), time)
        case "compaction":
            event.metadata.put("summary", MonitorText.clean(row.string("summary"), max: 300))
            compaction(started: false, at: time)
        default: break
        }
    }

    private mutating func consumeHermes(_ row: Object, _ time: Date?) {
        if !row.string("session_id", "sessionId").isEmpty { event.sessionID = row.string("session_id", "sessionId") }
        if !row.string("cwd").isEmpty { event.cwd = row.string("cwd") }
        if !row.string("title").isEmpty { title(row.string("title")) }
        consumeMessage(row, time)
    }

    private mutating func consumeMessage(_ row: Object, _ time: Date?) {
        if !row.string("model").isEmpty { event.model = row.string("model") }
        let text = MonitorJSON.text(row["content"] ?? row["text"])
        switch row.string("role", "type") {
        case "user", "human": user(text, at: time)
        case "assistant", "model":
            let stop = row.string("stopReason", "finish_reason", "stop_reason")
            let calls = row.objects("content").filter { ["toolCall", "tool_call", "tool_use"].contains($0.string("type")) }
            noteUsage(row.object("usage"),time:time,id:row.string("id"))
            if !text.isEmpty { assistant(text, at: time, finished: calls.isEmpty && stop != "tool_calls") }
            for call in calls { tool(call.string("name"), input: call["arguments"] as? Object ?? call.object("input"), at: time) }
            for entry in row.objects("tool_calls") {
                let function = entry.object("function")
                tool(function.string("name"), input: MonitorJSON.object(function.string("arguments")), at: time)
            }
            if ["error", "failed"].contains(stop) { setPhase(.failed, at: time) }
        case "tool", "toolResult", "tool_result": finishTool(at: time)
        default: break
        }
    }
}
