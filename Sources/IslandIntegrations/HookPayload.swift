import Foundation
import IslandCore

/// Decodes public hook formats. The original tool input stays on the client
/// and is sent back only where the host requires it for the user's answer.
public struct HookPayload: Sendable {
    public let events: [IslandEvent]
    public let interactive: Bool
    public let eventName: String
    public let warnings: [String]
    public let validationErrors: [String]
    public let defaultOutput: String
    let source: String
    let inputData: Data
    let sessionRule: Data?
    let pluginReply: Bool
    let metadataData: Data
    let formData: Data?

    public static func validate(_ data: Data, source: String, eventName: String? = nil,
                                root: URL = IslandPaths.root) -> [String: Any] {
        do {
            let parsed = try parse(data, source: source, eventName: eventName, root: root)
            var resolved = (try? JSONSerialization.jsonObject(with: parsed.metadataData) as? HookJSON) ?? [:]
            resolved["source"] = source
            resolved["hook_event_name"] = parsed.eventName
            resolved["session_id"] = parsed.events.first?.sessionID
            resolved["interactive"] = parsed.interactive
            return ["ok": parsed.validationErrors.isEmpty, "errors": parsed.validationErrors,
                    "warnings": parsed.warnings, "resolved": resolved]
        } catch {
            return ["ok": false, "errors": [error.localizedDescription], "warnings": [] as [String],
                    "resolved": HookJSON()]
        }
    }

    public static func parse(_ data: Data, source: String, eventName: String? = nil,
                             root: URL = IslandPaths.root, environment: [String:String] = [:]) throws -> HookPayload {
        guard HookManifest.validSource(source) else { throw IntegrationError.invalid("source") }
        guard data.count <= IntegrationFiles.limit else { throw IntegrationError.tooLarge }
        guard !data.isEmpty, let object = try? JSONSerialization.jsonObject(with: data) as? HookJSON else {
            throw IntegrationError.invalid("JSON object required")
        }
        let manifest = HookManifest(source: source, root: root)
        let fields = manifest.map(object, override: eventName)
        let event = fields.text("hook_event_name")
        guard !event.isEmpty, event.utf8.count < 128 else { throw IntegrationError.invalid("hook_event_name") }
        let metadata = HookMetadata(fields)
        var warnings = metadata.warnings
        if let issue = manifest.error { warnings.append(issue) }

        var info = TerminalHints.capture(environment)
        info["source"] = manifest.custom ? "custom" : "hook"
        info["hookEvent"] = event
        for key in ["project", "fallback_title", "effort", "host_label"] { info[key] = metadata.display[key] }
        for (key, value) in metadata.jump { info["ext." + key] = value }
        if manifest.custom {
            info["displayName"] = manifest.displayName
            let bundle = manifest.values.text("bundleIdentifier")
            if bundle.utf8.count < 192, HookText.matches(bundle, #"\A[a-zA-Z0-9.-]+\z"#) {
                info["bundle_id"] = bundle
                info["hostBundleID"] = bundle
            }
        }
        let rawID = fields.text("session_id", "conversation_id", "thread_id", "session", "chat_id", "session_uuid")
        let candidate = rawID.isEmpty ? UUID().uuidString : rawID
        if rawID.isEmpty { warnings.append("No session_id. A temporary ID will be used.") }
        guard candidate.utf8.count <= 512, HookText.clean(candidate, max: 512) == candidate else {
            throw IntegrationError.invalid("session_id")
        }
        info["raw_session_id"] = candidate
        var sessionID = candidate
        if manifest.custom && candidate.hasPrefix(source + "-") && candidate.count > source.count + 1 {
            sessionID = String(candidate.dropFirst(source.count + 1))
        }
        if manifest.custom { info["jump_session_id"] = source + "-" + sessionID }
        let parent = fields.text("parent_session_id", "parent_id", "parent_thread_id")
        if !parent.isEmpty { info["parentID"] = HookText.clean(parent, max: 512) }
        let agentID = HookText.clean(fields.text("agent_id", "subagent_id", "subagent_session_id"), max: 512)
        if !agentID.isEmpty && agentID != sessionID &&
            (event == "SubagentStart" || event == "SubagentStop" || source == "claude" && !fields.text("agent_type").isEmpty || ["kimicode","kimi"].contains(source) && agentID != "main") {
            info["parentID"] = info["parentID"] ?? sessionID
            sessionID = agentID
        }
        let transcript = fields.text("transcript_path")
        if transcript.hasPrefix("/"), transcript.utf8.count < 4096 { info["transcriptPath"] = HookText.clean(transcript, max: 4096) }
        for (field, key) in ["turn_id":"turnID", "tool_use_id":"toolUseID", "permission_mode":"permissionMode",
                             "branch":"branch", "agent_type":"role", "notification_type":"notificationType"] {
            let value = fields.text(field)
            if !value.isEmpty { info[key] = HookText.redact(HookText.clean(value, max: 200)) }
        }

        if source == "codex" {
            let role = fields.text("agent_role", "agentRole")
            if role == "memory_consolidation" || role == "memory_writer" { info["role"] = role }
        }
        let original = fields.text("original_event_name")
        let input = fields.dict("tool_input", "tool_args", "arguments", "params", "input")
        let tool = HookText.clean(fields.text("tool_name", "tool", "function_name", "mcp_tool_name").nonempty
                                  ?? Self.impliedTool(original), max: 160)
        let inputName = HookManifest.fold(tool)
        let isTool = event == "PreToolUse" || event == "PermissionRequest"
        let question = isTool && ["askuserquestion","askuser","requestuserinput","question","askquestion"].contains(inputName)
        let plan = isTool && ["exitplanmode","planexit","submitplan"].contains(inputName)
        var phase = Self.phase(event, fields: fields)
        if question || event == "Elicitation" || event == "Question" { phase = .question }
        if plan || event == "PlanReview" { phase = .plan }
        if !Self.knownEvent(event) { warnings.append("Unknown event. Map it with eventMap to select its phase.") }

        let pluginReply = ["opencode","pi","ohmypi","hermes","openclaw","dsh"].contains(source)
            && fields.text("bridge_protocol") == "island.v1"
        var interactive = !manifest.custom && !rawID.isEmpty && phase.interactive && (
            (event == "PermissionRequest" && ["claude","codex","copilot","qoder","qodercn","qwen","codebuddy","zcode"].contains(source) && phase == .approval) ||
            (source == "claude" && (question || plan || event == "Elicitation")) ||
            (pluginReply && ["PermissionRequest","Question","PlanReview"].contains(event)))
        if input.boolean("requestSandboxBypass") || input.boolean("request_sandbox_bypass") ||
            input.boolean("dangerouslyDisableSandbox") || !metadata.errors.isEmpty { interactive = false }
        let form = event == "Elicitation" ? fields.dict("requested_schema") : [:]
        let questions = event == "Elicitation" ? Self.formQuestions(form, message: fields.text("message")) :
            Self.questions(input: input, fallback: fields, enabled: phase == .question)
        if phase == .question && questions.isEmpty { interactive = false }
        let planText = input.text("plan","markdown").nonempty ?? fields.text("plan")
        if phase == .plan {
            let cleanPlan = HookText.redact(HookText.clean(planText, max: 131072, multiline: true))
            if cleanPlan.isEmpty || cleanPlan != planText.trimmingCharacters(in: .whitespacesAndNewlines) { interactive = false }
            if cleanPlan.count > 90000 || cleanPlan.lazy.filter({ $0.isNewline }).prefix(1600).count >= 1600 {
                interactive = false
            }
            if let permissions = input["allowedPrompts"] as? [HookJSON], !permissions.isEmpty {
                let rawPermissions = IntegrationFiles.text(permissions,pretty:true)
                let clean = HookText.redact(HookText.clean(rawPermissions,max:16384,multiline:true))
                if clean != rawPermissions { interactive = false }
                info["permissions"] = clean
            }
            info["plan"] = cleanPlan
        }

        let roots = fields["workspace_roots"] as? [String]
        let cwd = HookText.clean(fields.text("cwd","directory","working_directory","workspace").nonempty
                                ?? roots?.first ?? "", max: 4096)
        let title = metadata.display["title"] ?? HookText.redact(HookText.clean(fields.text("session_title","thread_title","agent_name")))
        let prompt = event == "UserPromptSubmit" || event == "SubagentStart" || event == "SessionStart"
            ? HookText.redact(HookText.clean(fields.text("prompt","user_prompt","user_message","message","text"), max: 12288, multiline: true)) : ""
        let model = metadata.display["model"] ?? HookText.clean(fields.text("model", "model_name", "model_id"), max: 80)
        let rawMessage = fields.text("last_assistant_message","prompt_response","response_text","assistant_message","response","message","error_message","error")
        var message = HookText.redact(HookText.clean(rawMessage, max: 32768, multiline: true))
        if ["PreCompact","PostCompact"].contains(event) { info["compact"] = event == "PreCompact" ? "start" : "end" }
        if event == "AfterAgentResponse" { message = HookText.redact(HookText.clean(fields.text("text", "message"), max: 32768, multiline: true)) }
        if message.isEmpty && phase == .approval {
            message = HookText.redact(HookText.clean(input.text("description","reason","justification"), max: 3000, multiline: true))
        }
        let details = Self.toolDetails(fields: fields, input: input, tool: tool, phase: phase)
        if phase == .approval && (tool.isEmpty || !details.safe) { interactive = false }
        info.merge(details.metadata) { _, new in new }
        if interactive && phase == .approval && source == "claude" && event == "PermissionRequest" {
            if let rule = Self.matchingRule(fields: fields, tool: tool, input: input) {
                info["allowSession"] = "true"
                info["sessionRule"] = rule
            }
        }
        if phase.interactive && !interactive {
            info["jumpOnly"] = "true"
            if !manifest.custom { warnings.append("This request must be handled in the host.") }
        }

        let owner = [info["hostBundleID"], info["host"],info["term_program"]].compactMap { $0 }.joined(separator:" ").lowercased()
        let family: String
        if source == "codebuddy" && owner.contains("workbuddy") { family = "workbuddy" }
        else if source == "copilot" && owner.contains("com.microsoft.vscode") { family = "vscodeagent" }
        else { family = source }
        var item = IslandEvent(agent: family, sessionID: sessionID, phase: phase,
                               cwd: cwd, title: title, prompt: prompt, message: message, tool: tool,
                               command: details.command, model: model, questions: questions, metadata: info)
        var events = [item]
        if event == "PostToolUse", manifest.terminates(tool: tool, input: input) {
            item.phase = .completed
            item.metadata["hookEvent"] = "Stop"
            item.tool = ""
            item.command = ""
            events.append(item)
        }
        let sessionRule = info["sessionRule"].map { Data($0.utf8) }
        return HookPayload(events: events, interactive: interactive, eventName: event, warnings: warnings,
                           validationErrors: metadata.errors, defaultOutput: manifest.stdoutResponse, source: source,
                           inputData: try IntegrationFiles.json(input), sessionRule: sessionRule, pluginReply: pluginReply,
                           metadataData: try IntegrationFiles.json(metadata.resolved), formData: form.isEmpty ? nil : try IntegrationFiles.json(form))
    }

    static func knownEvent(_ name: String) -> Bool {
        ["SessionStart","SessionEnd","Stop","StopFailure","PreToolUse","PostToolUse","PostToolUseFailure",
         "PermissionRequest","PermissionResult","PermissionDenied","UserPromptSubmit","SubagentStart","SubagentStop",
         "TaskCreated","TaskCompleted","PostToolBatch","AfterAgentResponse","AfterAgentThought","PreCompact","PostCompact",
         "Question","PlanReview","Elicitation","ElicitationResult","Notification","Interrupt","TeammateIdle"].contains(name)
    }

    static func phase(_ event: String, fields: HookJSON) -> IslandPhase {
        switch event {
        case "SessionStart", "TeammateIdle": return .idle
        case "SessionEnd": return .ended
        case "SubagentStart": return .started
        case "Stop", "SubagentStop":
            let status = fields.text("status","reason").lowercased()
            if ["error","failed","failure"].contains(status) { return .failed }
            if ["aborted","cancelled","canceled","interrupted"].contains(status) { return .waiting }
            return .completed
        case "StopFailure": return .failed
        case "Interrupt": return .waiting
        case "PermissionRequest": return .approval
        case "Notification":
            switch HookManifest.fold(fields.text("notification_type","type")) {
            case "permissionprompt","toolpermission","permissionrequest","permission": return .approval
            case "elicitationdialog","question","questionprompt": return .question
            case "idleprompt","waitingforinput": return .waiting
            default: return .idle
            }
        default: return .working
        }
    }

    static func impliedTool(_ name: String) -> String {
        switch HookManifest.fold(name) {
        case "beforeshellexecution","aftershellexecution": return "Bash"
        case "beforemcpexecution","aftermcpexecution": return "MCP"
        case "beforereadfile": return "Read"
        case "afterfileedit": return "Edit"
        case "precompact","postcompact": return "Compact"
        default: return ""
        }
    }

    static func matchingRule(fields: HookJSON, tool: String, input: HookJSON) -> String? {
        // Restrict the optional session button to a single exact command.
        // Never forward setMode, wildcard, directory or persistence suggestions.
        guard ["Bash","PowerShell"].contains(tool), let values = fields["permission_suggestions"] as? [HookJSON] else { return nil }
        let command = input.text("command")
        guard !command.isEmpty, !command.contains("*"), !command.contains("\n") else { return nil }
        for suggestion in values {
            guard suggestion.text("type") == "addRules", suggestion.text("behavior") == "allow",
                  let rules = suggestion["rules"] as? [HookJSON], rules.count == 1,
                  rules[0].text("toolName") == tool, rules[0].text("ruleContent") == command else { continue }
            return command
        }
        return nil
    }
}
