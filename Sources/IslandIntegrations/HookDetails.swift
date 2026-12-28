import Foundation
import IslandCore

extension HookPayload {
    static func questions(input: HookJSON, fallback: HookJSON, enabled: Bool) -> [IslandQuestion] {
        guard enabled else { return [] }
        let source = input.isEmpty ? fallback : input
        let raw = (source["questions"] as? [HookJSON]) ?? [source]
        guard !raw.isEmpty, raw.count <= 32 else { return [] }
        var result = [IslandQuestion]()
        for (index, field) in raw.enumerated() {
            if field.boolean("isSecret") || field.boolean("is_secret") || field.boolean("secret") { return [] }
            let text = field.text("question", "prompt", "message")
            let id = field.text("id").nonempty ?? "q\(index + 1)"
            guard !text.isEmpty, text.utf8.count <= 16384,
                  HookText.clean(text, max: 16384, multiline: true) == text.trimmingCharacters(in: .whitespacesAndNewlines),
                  HookText.redact(text) == text, HookText.clean(id, max: 256) == id,
                  !result.contains(where: { $0.id == id || $0.question == text }) else { return [] }
            var options = [IslandOption]()
            let choices = (field["options"] ?? field["choices"]) as? [Any] ?? []
            guard choices.count <= 128 else { return [] }
            for choice in choices {
                let fields = choice as? HookJSON ?? [:]
                let label = (choice as? String) ?? fields.text("label","name","value")
                guard !label.isEmpty, HookText.clean(label, max: 2048) == label, HookText.redact(label) == label,
                      !options.contains(where: { $0.label == label }) else { return [] }
                let desc = HookText.clean(fields.text("description","detail"), max: 4096, multiline: true)
                options.append(IslandOption(label, description: HookText.redact(desc)))
            }
            let allowText = field["custom"] == nil && field["allowText"] == nil || field.boolean("custom") || field.boolean("allowText")
            if !allowText && options.isEmpty { return [] }
            let multiple = field.boolean("multiSelect") || field.boolean("multi_select") || field.boolean("multiple")
            let header = HookText.redact(HookText.clean(field.text("header", "title"), max: 256))
            result.append(IslandQuestion(id: id, header: header, question: text, options: options,
                                         multiSelect: multiple, allowText: allowText))
        }
        return result
    }

    static func formQuestions(_ schema: HookJSON, message: String) -> [IslandQuestion] {
        guard schema.text("type") == "object", let fields = schema["properties"] as? [String:HookJSON],
              !fields.isEmpty, fields.count <= 24 else { return [] }
        var forms = [IslandQuestion]()
        for key in fields.keys.sorted() {
            guard let field = fields[key], !key.isEmpty, HookText.clean(key, max: 128) == key,
                  !HookText.matches(key, #"(?i)pass(word)?|token|secret|api.?key|credential"#) else { return [] }
            let options: [String]
            switch field.text("type") {
            case "boolean": options = ["true","false"]
            case "string":
                guard field["format"] == nil, field["pattern"] == nil,
                      field["minLength"] == nil, field["maxLength"] == nil else { return [] }
                options = field["enum"] as? [String] ?? []
            default: return []
            }
            guard options.count <= 128, options.allSatisfy({ !$0.isEmpty && HookText.clean($0, max: 2048) == $0 && HookText.redact($0) == $0 }) else { return [] }
            let label = field.text("title","description").nonempty ?? key
            let title = HookText.redact(HookText.clean(message, max: 256))
            forms.append(IslandQuestion(id: key, header: title, question: HookText.redact(HookText.clean(label, max: 4096)),
                                        options: options.map { IslandOption($0) }, allowText: options.isEmpty))
        }
        return forms
    }

    static func toolDetails(fields: HookJSON, input: HookJSON, tool: String, phase: IslandPhase)
        -> (command: String, safe: Bool, metadata: [String:String]) {
        var info = [String:String]()
        let filename = input.text("file_path", "filePath", "path", "notebook_path").nonempty ?? fields.text("file_path", "path")
        if !filename.isEmpty {
            let path = HookText.redact(HookText.clean(filename, max: 4096))
            info["files"] = IntegrationFiles.text([path])
        }
        let proposed = input.text("command","cmd","command_line","script","patch").nonempty ?? fields.text("command","cmd")
        let supplied = input.text("diff").nonempty ?? fields.text("diff")
        let path = filename.isEmpty ? "file" : filename
        let isEdit = ["edit","write","multiedit","replace","write_file","create"].contains(tool.lowercased())
        let isPatch = tool.lowercased() == "apply_patch"
        var safe = true
        // Never let a secondary diff field hide the actual shell command.
        var diff = phase == .approval ? "" : supplied
        if diff.isEmpty && ["edit", "write", "multiedit", "replace", "write_file", "create"].contains(tool.lowercased()) {
            let edits = (input["edits"] as? [HookJSON]) ?? [input]
            if edits.count > 128 { safe = false }
            var blocks = [String]()
            for edit in edits.prefix(128) {
                let before = edit.text("old_string","oldString","old_text")
                let after = edit.text("new_string","newString","content","new_text","file_text")
                if before.isEmpty && after.isEmpty { continue }
                let removed = before.isEmpty ? "" : "-" + before.replacingOccurrences(of: "\n", with: "\n-") + "\n"
                let added = after.isEmpty ? "" : "+" + after.replacingOccurrences(of: "\n", with: "\n+") + "\n"
                let note = edit.boolean("replace_all") || edit.boolean("replaceAll") ? "@@ Replace all @@\n" : ""
                blocks.append(note + removed + added)
            }
            if !blocks.isEmpty { diff = "--- \(filename.isEmpty || tool == "Write" ? "/dev/null" : path)\n+++ \(path)\n" + blocks.joined(separator: "@@\n") }
        }
        if (isPatch || phase != .approval) && proposed.hasPrefix("*** Begin Patch") {
            diff = proposed
            let files = proposed.components(separatedBy: "\n").compactMap { line -> String? in
                for prefix in ["*** Add File: ","*** Update File: ","*** Delete File: ","*** Move to: "] where line.hasPrefix(prefix) {
                    return HookText.clean(String(line.dropFirst(prefix.count)), max: 4096)
                }
                return nil
            }
            if !files.isEmpty { info["files"] = IntegrationFiles.text(Array(files.prefix(128))) }
        }
        if !diff.isEmpty {
            info["diff"] = HookText.redact(HookText.clean(diff, max: 65536, multiline: true))
            if diff.lazy.filter({ $0.isNewline }).prefix(2500).count >= 2500 { safe = false }
        }
        if let entries = (input["todos"] ?? input["plan"] ?? fields["tasks"]) as? [HookJSON] {
            let tasks = entries.prefix(128).compactMap { entry -> [String:String]? in
                let title = HookText.redact(HookText.clean(entry.text("content","subject","title","step"), max: 512))
                guard !title.isEmpty else { return nil }
                return ["title": title, "status": HookText.clean(entry.text("status").nonempty ?? "pending", max: 32)]
            }
            info["tasks"] = IntegrationFiles.text(tasks)
        }
        if phase == .question || phase == .plan { return ("", true, info) }

        let isApproval = phase == .approval
        var command = proposed.nonempty ?? filename.nonempty ?? input.text("pattern", "url", "query", "description", "prompt")
        if isApproval {
            if isEdit && (filename.isEmpty || diff.isEmpty || !proposed.isEmpty) { safe = false }
            if isPatch && (proposed.isEmpty || diff.isEmpty) { safe = false }
            if ["bash","powershell","shell","exec_command"].contains(tool.lowercased()) {
                if proposed.isEmpty { safe = false }
                let extra = input.filter { !["command","cmd","description","justification","reason","workdir","cwd","working_directory","timeout","timeout_ms"].contains($0.key) }
                if !extra.isEmpty { command += "\n" + IntegrationFiles.text(extra,pretty:true) }
            }
            // A command or a path alone does not describe an MCP operation.
            // Show the complete structured input for unknown tools.
            if !["bash","powershell","shell","exec_command","apply_patch","read","edit","write","multiedit"].contains(tool.lowercased()),
               !input.isEmpty {
                command = IntegrationFiles.text(input, pretty: true)
            }
            if let working = input.text("workdir","cwd","working_directory").nonempty {
                info["workingDirectory"] = HookText.clean(working, max: 4096)
                command = working + "\n" + command
            }
        }
        if command.isEmpty, let array = input["command"] as? [String] { command = IntegrationFiles.text(array) }
        if command.isEmpty && !input.isEmpty { command = IntegrationFiles.text(input, pretty: isApproval) }
        let cleaned = HookText.redact(HookText.clean(command, max: isApproval ? 65536 : 4096, multiline: true))
        let complete = cleaned == command.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !cleaned.isEmpty && (diff.isEmpty || info["diff"] == diff.trimmingCharacters(in: .whitespacesAndNewlines))
        return (cleaned, safe && complete, info)
    }
}
