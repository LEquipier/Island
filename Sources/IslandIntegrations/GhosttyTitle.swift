import Darwin
import Foundation
import IslandCore

enum GhosttyTitle {
    static func text(event: IslandEvent, format: String) -> String? {
        let suffix = String(event.sessionID.suffix(8))
        guard HookText.matches(suffix, #"\A[a-zA-Z0-9_-]{1,8}\z"#), event.parentKey == nil else { return nil }
        let name = HookText.clean(event.projectName, max: 90)
        let project = HookText.redact(name) == name && !name.isEmpty ? name : event.agentName
        let proposed = HookText.clean(event.title.nonempty ?? event.prompt, max: 120)
        let safe = HookText.redact(proposed) == proposed && !proposed.contains("[redacted]") ? proposed : ""
        let title: String
        switch format {
        case "prompt": title = safe.nonempty ?? project
        case "projectAndPrompt": title = safe.isEmpty ? project : project + " · " + safe
        default: title = project
        }
        let tag = " [I-\(suffix)]"
        return HookText.clean(title, max:90 - tag.count) + tag
    }

    static func apply(_ event: IslandEvent, paths: IntegrationPaths, environment: [String:String]) {
        guard environment["TERM_PROGRAM"]?.lowercased() == "ghostty",
              ["SessionStart", "UserPromptSubmit"].contains(event.metadata["hookEvent"] ?? "") || !event.title.isEmpty,
              let data = try? IntegrationFiles.read(paths.root.appendingPathComponent("ghostty-title.json"), limit:8192),
              let config = try? JSONSerialization.jsonObject(with:data) as? HookJSON,
              config.boolean("enabled"), let title = text(event:event,format:config.text("format")) else { return }
        // Write the title only to this process's own controlling terminal.
        let fd = open("/dev/tty", O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard isatty(fd) == 1 else { return }
        let dataOut = Data(("\u{1b}]2;" + title + "\u{7}").utf8)
        _ = dataOut.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }
}
