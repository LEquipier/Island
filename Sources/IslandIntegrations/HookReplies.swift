import Foundation
import IslandCore

extension HookPayload {
    /// Do not broaden the action when a host cannot express the requested
    /// decision. "{}" lets its normal interactive permission flow continue.
    public func output(for reply: IslandReply) -> String {
        guard interactive, reply.action != .passthrough, let event = events.first else { return defaultOutput }
        var allow = false
        var updated: HookJSON?
        var rules: [HookJSON]?
        switch reply.action {
        case .allow:
            guard event.phase == .approval || event.phase == .plan else { return defaultOutput }
            allow = true
            if event.phase == .plan { updated = input }
        case .allowSession:
            guard event.phase == .approval, source == "claude", eventName == "PermissionRequest",
                  let sessionRule, let rule = String(data: sessionRule, encoding: .utf8) else { return defaultOutput }
            rules = [["type":"addRules","behavior":"allow","destination":"session",
                      "rules":[["toolName":event.tool, "ruleContent":rule]]]]
            allow = true
        case .feedback:
            guard event.phase == .plan, !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return defaultOutput }
        case .deny:
            guard event.phase == .approval || event.phase == .plan else { return defaultOutput }
        case .answer:
            guard event.phase == .question, !event.questions.isEmpty else { return defaultOutput }
            var answers = [String:String]()
            for question in event.questions {
                guard let values = reply.answers[question.id], !values.isEmpty,
                      question.multiSelect || values.count == 1,
                      values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 65535 }),
                      question.allowText || values.allSatisfy({ question.options.map(\.label).contains($0) }) else { return defaultOutput }
                answers[question.question] = values.joined(separator: ", ")
            }
            if eventName == "Elicitation" { return formResponse(event: event, reply: reply) }
            updated = input
            updated?["answers"] = answers
            allow = true
        case .passthrough: return defaultOutput
        }
        if pluginReply {
            return (try? String(decoding: JSONEncoder().encode(reply), as: UTF8.self)) ?? defaultOutput
        }
        let reason = String(reply.text.prefix(65535)).nonempty ?? "Declined by the user."
        var output: HookJSON = ["hookEventName": eventName]
        switch eventName {
        case "PreToolUse" where source == "claude":
            output["permissionDecision"] = allow ? "allow" : "deny"
            if allow { output["updatedInput"] = updated }
            else { output["permissionDecisionReason"] = reason }
        case "PermissionRequest":
            var decision: HookJSON = ["behavior": allow ? "allow" : "deny"]
            if !allow { decision["message"] = reason }
            if source == "copilot" { return IntegrationFiles.text(decision) }
            if source == "claude", allow {
                decision["updatedInput"] = updated
                decision["updatedPermissions"] = rules
            }
            output["decision"] = decision
        default: return defaultOutput
        }
        return IntegrationFiles.text(["hookSpecificOutput": output])
    }

    private var input: HookJSON { (try? JSONSerialization.jsonObject(with: inputData) as? HookJSON) ?? [:] }

    private func formResponse(event: IslandEvent, reply: IslandReply) -> String {
        guard let formData, let form = try? JSONSerialization.jsonObject(with: formData) as? HookJSON,
              let properties = form["properties"] as? [String:HookJSON] else { return defaultOutput }
        var content = HookJSON()
        for field in event.questions {
            guard let answer = reply.answers[field.id]?.first else { return defaultOutput }
            if properties[field.id]?.text("type") == "boolean" {
                guard let boolean = Bool(answer) else { return defaultOutput }
                content[field.id] = boolean
            } else { content[field.id] = answer }
        }
        return IntegrationFiles.text(["hookSpecificOutput": ["hookEventName":"Elicitation","action":"accept","content":content]])
    }
}
