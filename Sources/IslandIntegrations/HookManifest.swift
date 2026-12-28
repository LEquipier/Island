import Foundation
import IslandCore

typealias HookJSON = [String: Any]

enum HookText {
    static func clean(_ string: String, max: Int = 160, multiline: Bool = false) -> String {
        let filtered = string.unicodeScalars.filter { scalar in
            if multiline && [9, 10].contains(scalar.value) { return true }
            if CharacterSet.controlCharacters.contains(scalar) { return false }
            switch scalar.value {
            case 0x061c, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0xfeff:
                return false
            default: return true
            }
        }
        let text = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(max))
    }

    static func matches(_ string: String, _ pattern: String) -> Bool {
        string.range(of: pattern, options: .regularExpression) != nil
    }

    /// The protocol is best effort. Redact common credential shapes before
    /// data reaches the panel and never log prompts, commands or answers.
    static func redact(_ value: String) -> String {
        var text = value
        for pattern in [
            #"(?i)\b(?:Bearer\s+|Basic\s+)[A-Za-z0-9._~+/\-=]{8,}"#,
            #"\b(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-)[A-Za-z0-9_-]{12,}"#,
            #"(?i)(?:\b[A-Za-z0-9_]{0,64}?(?:api[_-]?key|access[_-]?token|auth[_-]?token|password|secret|private[_-]?key)|--(?:token|password))["']?\s*(?:[=:]|\s)\s*(?:"[^"]*"|'[^']*'|[^\s,;&}]+)"#,
            #"(?i)https?://[^\s/@]+:[^\s/@]+@[^\s]+"#
        ] {
            text = text.replacingOccurrences(of: pattern, with: "[redacted]", options: .regularExpression)
        }
        return text
    }
}

extension Dictionary where Key == String, Value == Any {
    func text(_ names: String...) -> String {
        for name in names {
            if let value = self[name] as? String, !value.isEmpty { return value }
        }
        return ""
    }

    func dict(_ names: String...) -> HookJSON {
        for name in names {
            if let value = self[name] as? HookJSON { return value }
            if let value = self[name] as? String, value.hasPrefix("{"),
               let object = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? HookJSON { return object }
        }
        return [:]
    }

    func boolean(_ key: String) -> Bool {
        guard let number = self[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }
}

struct HookManifest {
    static let builtins: Set<String> = [
        "claude", "codex", "zcode", "gemini", "antigravity", "cursor", "trae", "opencode",
        "mimocode", "devin", "droid", "qoder", "qodercn", "qoderwork", "qwenwork", "qwen", "grok",
        "copilot", "vscodeagent", "codebuddy", "workbuddy", "kiro", "kimi", "kimicode", "deepseek",
        "dsh", "mistralvibe", "gajaecode", "hermes", "amp", "pi", "ohmypi", "openclaw", "doubaowork"
    ]

    static func validSource(_ name: String) -> Bool {
        name.utf8.count <= 64 && HookText.matches(name, #"\A[a-z][a-z0-9_-]{0,63}\z"#) && !name.contains("_custom_")
    }

    let source: String
    let custom: Bool
    let values: HookJSON
    let error: String?

    init(source: String, root: URL) {
        self.source = source
        custom = !Self.builtins.contains(source)
        guard custom, Self.validSource(source) else {
            values = [:]
            error = nil
            return
        }
        let path = root.appendingPathComponent("integrations/\(source).json")
        do {
            if let data = try IntegrationFiles.read(path) {
                guard let object = try JSONSerialization.jsonObject(with: data) as? HookJSON else {
                    throw IntegrationError.invalid("manifest")
                }
                self.values = object
            } else {
                self.values = [:]
            }
            error = nil
        } catch {
            self.values = [:]
            self.error = "Ignoring invalid, oversized or unreadable agent manifest."
        }
    }

    var displayName: String {
        let value = HookText.clean(values.text("displayName"), max: 80)
        return value.isEmpty ? source.capitalized : value
    }

    var stdoutResponse: String {
        guard custom, let reply = values["stdoutResponse"] as? String else { return "{}" }
        return reply
    }

    func map(_ input: HookJSON, override: String?) -> HookJSON {
        var mapped = input
        if let map = values["fieldMap"] as? [String: String] {
            // Look up the original fields so chains of renames are deterministic.
            for name in map.keys.sorted() {
                guard let to = map[name], let value = input[name], !to.hasPrefix("_"), !name.hasPrefix("_") else { continue }
                mapped[to] = value
            }
        }
        let aliases: [String: String] = [
            "workspacepaths": "workspace_roots", "modelname": "model_name", "lastuserinput": "user_prompt",
            "rootconversationid": "parent_id", "hookeventname": "hook_event_name", "sessionid": "session_id", "conversationid": "conversation_id",
            "threadid": "thread_id", "agentid": "agent_id", "agenttype": "agent_type",
            "parentid": "parent_id", "parentsessionid": "parent_session_id", "agentname": "agent_name",
            "workingdirectory": "cwd", "workspaceroots": "workspace_roots", "turnid": "turn_id",
            "toolname": "tool_name", "toolinput": "tool_input", "toolargs": "tool_args",
            "tooluseid": "tool_use_id", "toolresponse": "tool_response", "notificationtype": "notification_type",
            "lastassistantmessage": "last_assistant_message", "transcriptpath": "transcript_path",
            "permissionmode": "permission_mode", "permissionsuggestions": "permission_suggestions",
            "requestedschema": "requested_schema"
        ]
        for key in mapped.keys.sorted() where !key.hasPrefix("_") {
            if let canonical = aliases[Self.fold(key)], mapped[canonical] == nil { mapped[canonical] = mapped[key] }
        }
        let original = override ?? mapped.text("hook_event_name")
        let named = (values["eventMap"] as? [String: String])?[original] ?? original
        mapped["hook_event_name"] = Self.canonical(named)
        mapped["original_event_name"] = named
        return mapped
    }

    static func fold(_ value: String) -> String {
        value.lowercased().filter { $0 != "_" && $0 != "-" }
    }

    static func canonical(_ value: String) -> String {
        let aliases: [String: String] = [
            "preinvocation": "UserPromptSubmit", "postinvocation": "PostToolBatch", "preagent": "UserPromptSubmit",
            "postagent": "Stop", "pretool": "PreToolUse", "posttool": "PostToolUse", "postcompaction": "PostCompact",
            "messagesubmit": "UserPromptSubmit", "toolcallbefore": "PreToolUse", "toolcallafter": "PostToolUse",
            "onerror": "StopFailure", "turnstarted": "UserPromptSubmit", "beforeagent": "UserPromptSubmit", "aftersubmitprompt": "UserPromptSubmit",
            "beforesubmitprompt": "UserPromptSubmit", "userpromptsubmitted": "UserPromptSubmit",
            "beforetool": "PreToolUse", "beforetoolexecution": "PreToolUse", "beforeshellexecution": "PreToolUse",
            "beforemcpexecution": "PreToolUse", "beforereadfile": "PreToolUse",
            "aftertool": "PostToolUse", "aftertoolexecution": "PostToolUse", "aftershellexecution": "PostToolUse",
            "aftermcpexecution": "PostToolUse", "afterfileedit": "PostToolUse", "afteragent": "Stop",
            "erroroccurred": "StopFailure", "agentstop": "Stop", "agentturnend": "Stop",
            "agentturnstart": "UserPromptSubmit", "agentturncomplete": "Stop",
            "sessioncreated": "SessionStart", "sessionclose": "SessionEnd", "agentturnfailed": "StopFailure"
        ]
        let folded = fold(value)
        if let canonical = aliases[folded] { return canonical }
        let names = [
            "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
            "PermissionRequest", "PermissionDenied", "Notification", "Stop", "StopFailure", "SessionEnd",
            "PreCompact", "PostCompact", "SubagentStart", "SubagentStop", "TeammateIdle", "TaskCompleted",
            "TaskCreated", "Interrupt", "Elicitation", "ElicitationResult", "AfterAgentResponse", "AfterAgentThought",
            "PostToolBatch", "Question", "PlanReview"
        ]
        return names.first(where: { fold($0) == folded }) ?? value
    }

    func terminates(tool: String, input: HookJSON) -> Bool {
        guard !tool.isEmpty, let rules = values["terminatingTools"] as? [Any] else { return false }
        return rules.contains { rule in
            if let name = rule as? String { return name == tool }
            guard let object = rule as? HookJSON, object.text("name") == tool else { return false }
            if object["when"] == nil { return true }
            guard let conditions = object["when"] as? HookJSON else { return false }
            return conditions.allSatisfy { key, expected in
                guard let actual = input[key], let lhs = try? IntegrationFiles.json([actual]),
                      let rhs = try? IntegrationFiles.json([expected]) else { return false }
                return lhs == rhs
            }
        }
    }
}

struct HookMetadata {
    var display: [String: String] = [:]
    var jump: [String: String] = [:]
    var warnings: [String] = []
    var errors: [String] = []

    init(_ object: HookJSON) {
        if object.keys.contains(where: { $0.hasPrefix("_") }) { errors.append("Top-level fields beginning with _ are reserved.") }
        guard let raw = object["island"] else { return }
        guard let metadata = raw as? HookJSON else {
            errors.append("island must be an object.")
            return
        }
        if let version = metadata["version"] {
            guard let number = version as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(number), number.intValue == 1 else {
                errors.append("island.version must be the integer 1.")
                return
            }
        }
        let limits = ["title":160, "project":160, "fallback_title":160, "model":64, "effort":32, "host_label":64]
        for key in metadata.keys.sorted() {
            if key == "jump" || key == "version" { continue }
            if key.hasPrefix("_") {
                errors.append("Reserved metadata key.")
                continue
            }
            guard let max = limits[key] else {
                warnings.append("Ignored unsupported metadata key.")
                continue
            }
            guard let value = metadata[key] as? String else { errors.append("\(key) must be a string."); continue }
            let cleaned = HookText.clean(value, max: max)
            if cleaned != value { warnings.append("Trimmed or shortened \(key).") }
            if !cleaned.isEmpty { display[key] = HookText.redact(cleaned) }
        }
        guard let rawJump = metadata["jump"] else { return }
        guard let variables = rawJump as? HookJSON else { errors.append("jump must be an object."); return }
        if variables.count > 16 { errors.append("jump supports at most 16 entries.") }
        for key in variables.keys.sorted().prefix(16) {
            guard HookText.matches(key, #"\A[a-z][a-z0-9_]{0,31}\z"#),
                  let rawValue = variables[key] as? String, !rawValue.isEmpty, rawValue.utf8.count <= 512,
                  HookText.clean(rawValue, max: 512) == rawValue, HookText.redact(rawValue) == rawValue
            else { errors.append("Invalid jump variable name or value."); continue }
            jump[key] = rawValue
        }
    }

    var resolved: HookJSON {
        var fields: HookJSON = display
        if !jump.isEmpty { fields["jump"] = jump }
        return fields
    }
}
