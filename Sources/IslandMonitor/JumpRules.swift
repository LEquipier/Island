import Foundation
import Darwin
import IslandCore

public struct JumpRule: Equatable, Sendable, Identifiable {
    public var id: String { file.lastPathComponent }
    public let file: URL
    public let displayName: String
    public let bundleIdentifier: String
    public let template: String

    public init?(file: URL, displayName: String = "", bundleIdentifier: String, template: String) {
        guard Self.validBundle(bundleIdentifier), Self.validTemplate(template) else { return nil }
        self.file = file.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(file.lastPathComponent)
        self.displayName = displayName.trimmed.nonEmpty?.clipped(80) ?? bundleIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.template = template
    }

    public static func load(root: URL = IslandPaths.root) -> [JumpRule] {
        let directory = root.appendingPathComponent("integrations")
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { return [] }
        return LocalFile.children(directory).filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .prefix(256).compactMap { url in
                guard let stamp = FileStamp(url), stamp.mode & 0o022 == 0,
                      let data = LocalFile.read(url, limit: 1_048_576),
                      let object = MonitorJSON.object(data) else { return nil }
                let rule = object.object("jumpRule")
                guard rule.string("method") == "urlScheme" else { return nil }
                return JumpRule(file: url, displayName: object.string("displayName"),
                                bundleIdentifier: object.string("bundleIdentifier"), template: rule.string("template"))
            }
    }

    public func url(for event: IslandEvent) -> URL? {
        var values = [
            "session_id": event.metadata["jump_session_id"]?.nonEmpty ?? event.sessionID, "raw_session_id": event.metadata.firstValue("raw_session_id", "rawSessionID"),
            "cwd": event.cwd, "tty": event.metadata.firstValue("tty"), "pid": event.metadata.firstValue("pid"),
            "bundle_id": bundleIdentifier, "tmux_pane": event.metadata.firstValue("tmux_pane", "tmuxPane")
        ]
        for (key, value) in event.metadata.sorted(by: { $0.key < $1.key })
            .filter({ $0.key.matches(#"^ext\.[a-z][a-z0-9_]{0,31}$"#) && $0.value.utf8.count <= 512 }).prefix(16) {
            values[key] = value
        }
        return Self.expand(template, values: values)
    }

    static func validBundle(_ id: String) -> Bool {
        id.utf8.count <= 220 && id.matches(#"^[a-zA-Z0-9][a-zA-Z0-9-]*(?:\.[a-zA-Z0-9_-]+)+$"#)
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static let forbiddenSchemes: Set<String> = [
        "file", "data", "http", "https", "ftp", "ssh", "smb", "javascript", "tel", "mailto", "sms",
        "shortcuts", "x-apple.systempreferences", "x-apple.systemsettings", "x-apple-helpbasic", "x-man-page"
    ]

    static func validTemplate(_ text: String) -> Bool {
        guard text.utf8.count <= 4_096, !text.contains(where: \.isWhitespace),
              text.matches(#"^[A-Za-z][A-Za-z0-9+.-]{1,64}://[A-Za-z0-9._-]+"#),
              let scheme = text.split(separator: ":").first?.lowercased(), !forbiddenSchemes.contains(scheme) else { return false }
        return expand(text, values: [:]) != nil
    }

    private static func expand(_ text: String, values: [String: String]) -> URL? {
        var output = ""
        var input = text[...]
        while let start = input.firstIndex(of: "{") {
            guard let end = input[start...].firstIndex(of: "}") else { return nil }
            let name = String(input[input.index(after: start)..<end])
            guard name.matches(#"^(?:[A-Za-z_][A-Za-z0-9_]*|ext\.[a-z][a-z0-9_]{0,31})$"#) else { return nil }
            let replacement = values[name] ?? ""
            guard replacement.utf8.count <= 8_192 else { return nil }
            output += input[..<start]
            output += replacement.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
            input = input[input.index(after: end)...]
            if output.utf8.count > 32_768 { return nil }
        }
        output += input
        guard !output.contains("}"), !output.contains("{"), output.utf8.count <= 32_768,
              let components = URLComponents(string: output), let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil else { return nil }
        return components.url
    }

    /// New files only. Existing manifests may carry agent event maps, so never replace one.
    public static func create(root: URL = IslandPaths.root, name: String, bundle: String, template: String) throws -> JumpRule {
        let dir = root.appendingPathComponent("integrations", isDirectory: true)
        guard validBundle(bundle), validTemplate(template) else { throw JumpRuleError.invalid }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(dir.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0 else { throw JumpRuleError.unsafeDirectory }
        let file = dir.appendingPathComponent("jump-" + bundle.lowercased() + ".json")
        guard let rule = JumpRule(file: file, displayName: name, bundleIdentifier: bundle, template: template) else { throw JumpRuleError.invalid }
        let json: Object = ["bundleIdentifier": bundle, "displayName": rule.displayName,
                            "jumpRule": ["method": "urlScheme", "template": template]]
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: file, options: [.withoutOverwriting])
        return rule
    }
}

public enum JumpRuleError: LocalizedError {
    case invalid
    case unsafeDirectory
    public var errorDescription: String? {
        switch self {
        case .invalid: return IslandText.t("请检查应用标识符和 URL 模板。", "Check the bundle identifier and URL template.")
        case .unsafeDirectory: return IslandText.t("规则目录须为当前用户所有，且不能允许其他用户写入。", "The rules folder must be owned by you and not writable by others.")
        }
    }
}

struct JumpHost {
    static let orca = "com.stablyai.orca"
    static let terminal = "com.apple.Terminal"
    static let iterm = "com.googlecode.iterm2"
    static let ghostty = "com.mitchellh.ghostty"
    static let warp = "dev.warp.Warp-Stable"
    static func isWarp(_ bundle: String) -> Bool {
        bundle == warp || bundle == "dev.warp.Warp-Preview" || bundle == "dev.warp.Warp-Oss"
    }
    static let wezterm = "com.github.wez.wezterm"
    static let kitty = "net.kovidgoyal.kitty"
    static let cmux = "com.cmuxterm.app"
    static let otty = "io.appmakes.otty"
    static let kimiCode = "com.kimi.code.desktop"
    static let claude = "com.anthropic.claudefordesktop"
    static let codex = "com.openai.codex"
    static let chrome = "com.google.Chrome"
    static let safari = "com.apple.Safari"
    static let arc = "company.thebrowser.Browser"
    static let edge = "com.microsoft.edgemac"
    static let brave = "com.brave.Browser"
    static let zed = "dev.zed.Zed"
    static let openCode = "ai.opencode.desktop"
    static let vscode = "com.microsoft.VSCode"
    static let cursor = "com.todesktop.230313mzl4w4u92"
    static let antigravity = "com.google.antigravity"

    static let editors: [String: (scheme: String, folder: String)] = [
        vscode: ("vscode", ".vscode"), cursor: ("cursor", ".cursor"),
        antigravity: ("antigravity", ".antigravity-ide"),
        "com.google.antigravity-ide": ("antigravity-ide", ".antigravity-ide"),
        "com.microsoft.VSCodeInsiders": ("vscode-insiders", ".vscode-insiders"),
        "com.exafunction.windsurf": ("windsurf", ".windsurf"),
        "com.trae.app": ("trae", ".trae"), "cn.trae.app": ("trae-cn", ".trae-cn"),
        "com.visualstudio.code.oss": ("code-oss", ".vscode-oss")
    ]

    private static let aliases: [String: String] = [
        "terminal": terminal, "terminal.app": terminal, "apple_terminal": terminal,
        "iterm": iterm, "iterm2": iterm, "iterm.app": iterm, "ghostty": ghostty,
        "warp": warp, "warpterminal": warp, "wezterm": wezterm, "wezterm-gui": wezterm,
        "kitty": kitty, "cmux": cmux, "otty": otty, "orca": orca, "claude desktop": claude, "claude": claude,
        "codex": codex, "chatgpt": codex, "codex desktop": codex,
        "chrome": chrome, "google chrome": chrome, "safari": safari, "arc": arc, "microsoft edge": edge,
        "brave browser": brave, "zed": zed, "opencode": openCode, "cursor": cursor, "antigravity": antigravity,
        "vscode": vscode, "visual studio code": vscode, "vs code": vscode, "windsurf": "com.exafunction.windsurf",
        "trae": "com.trae.app", "trae cn": "cn.trae.app", "trae-cn": "cn.trae.app",
        "kimi code": kimiCode, "antigravity ide": "com.google.antigravity-ide", "devin": "com.exafunction.windsurf", "alacritty": "org.alacritty", "hyper": "co.zeit.hyper",
        "tabby": "org.tabby", "dsh": "com.deepseek.dsh"
    ]

    static func bundle(for event: IslandEvent, preferCodexApp: Bool = false) -> String? {
        let metadata = event.metadata
        let explicit = metadata.firstValue("hostBundleID", "bundle_id", "bundleIdentifier")
        if validBundleHint(explicit) { return explicit }
        if !metadata.firstValue("rex_block").isEmpty, let host = DesktopSource.installedID("Rex") { return host }
        if !metadata.firstValue("orca_terminal_handle", "orcaTerminalHandle", "orca_session_id").isEmpty { return orca }
        if !metadata.firstValue("otty_pane_id").isEmpty { return otty }
        if !metadata.firstValue("cmux_workspace_id", "cmux_surface_id", "cmuxWorkspaceID", "cmuxSurfaceID").isEmpty { return cmux }
        if !metadata.firstValue("iterm_session_id", "itermSessionID").isEmpty { return iterm }
        if !metadata.firstValue("ghostty_surface_id", "ghosttySurfaceID").isEmpty { return ghostty }
        if !metadata.firstValue("wezterm_pane", "weztermPane").isEmpty { return wezterm }
        if !metadata.firstValue("kitty_window_id", "kittyWindowID").isEmpty { return kitty }
        if !metadata.firstValue("warp_terminal_session_id", "warp_session_id").isEmpty { return warp }
        for key in ["terminal", "term_program", "host"] {
            if let value = metadata[key], let identifier = aliases[value.lowercased()] { return identifier }
            if let value = metadata[key], validBundleHint(value) { return value }
            if let value = metadata[key], let host = DesktopSource.installedID(value) { return host }
        }
        switch event.agent {
        case "claude-desktop": return claude
        case "workbuddy": return DesktopSource.installedID("WorkBuddy")
        case "qwenwork": return DesktopSource.installedID("QwenWork")
        case "qoderwork": return DesktopSource.installedID("QoderWork")
        case "doubaowork": return DesktopSource.installedID("Doubao Work")
        case "windsurf", "devin": return "com.exafunction.windsurf"
        case "kimicode": return DesktopSource.installedID("Kimi Code")
        case "dsh": return DesktopSource.installedID("DeepSeek Harness")
        case "codex": return preferCodexApp ? codex : nil
        case "cursor": return cursor
        case "vscodeagent": return vscode
        case "opencode": return openCode
        case "antigravity", "agy": return antigravity
        default: return nil
        }
    }

    static func validBundleHint(_ value: String) -> Bool {
        JumpRule.validBundle(value) && !["iTerm.app", "Terminal.app"].contains(value)
    }

    static func marker(for session: String) -> String? {
        let suffix = String(session.suffix(8))
        guard suffix.matches(#"^[A-Za-z0-9_-]{1,8}$"#) else { return nil }
        return "[I-\(suffix)]"
    }

    // Cursor's desktop Agent IDs and terminal sessions are distinct. Do not
    // mistake a generic CLI UUID or an SSH relay's ID for a desktop conversation.
    static func cursorConversation(_ event: IslandEvent) -> String? {
        let m = event.metadata
        guard event.agent == "cursor", event.parentKey == nil,
              m["remote"]?.nonEmpty == nil, !["ssh", "localRelay", "process"].contains(m["source"] ?? ""),
              m.firstValue("tty", "tmuxPane", "tmux_pane", "zellij_pane_id", "herdr_pane_id").isEmpty else { return nil }
        let identifier = m.firstValue("cursorAgentID", "conversationID", "conversation_id")
        guard UUID(uuidString: identifier) != nil else { return nil }
        return identifier
    }

    static func existingLink(for event: IslandEvent, bundle: String, warpTabs: Bool = true) -> URL? {
        guard event.metadata["remote"]?.nonEmpty == nil,
              !["ssh", "localRelay"].contains(event.metadata["source"] ?? "") else { return nil }
        if isWarp(bundle) {
            let raw = event.metadata.firstValue("warp_terminal_session_id", "warp_session_id")
            guard warpTabs, UUID(uuidString: raw) != nil || raw.matches(#"\A[0-9a-fA-F]{32}\z"#) else { return nil }
            let id = raw.replacingOccurrences(of: "-", with: "").lowercased()
            let scheme = bundle == warp ? "warp" : (bundle.hasSuffix("Oss") ? "warposs" : "warppreview")
            return URL(string: scheme + "://session/" + id)
        }
        if bundle == cursor, let id = cursorConversation(event) {
            return URL(string: "cursor://anysphere.cursor-deeplink/agent?id=" + id)
        }
        if bundle == otty {
            let pane = event.metadata.firstValue("otty_pane_id")
            guard pane.matches(#"^[A-Za-z0-9_-]{2,160}$"#), !["current", "last"].contains(pane) else { return nil }
            return URL(string: "otty://pane/" + pane)
        }
        let id = event.metadata.firstValue("desktopBridgeID", "desktop_session_id", "conversationID", "conversation_id").nonEmpty ?? event.sessionID
        guard id.matches(#"^[A-Za-z0-9_-]{6,210}$"#) else { return nil }
        if event.agent == "workbuddy", UUID(uuidString:id) != nil {
            let international = event.metadata["host"] == "WorkBuddy AI" || bundle == "com.workbuddy.workbuddy-ai"
            let scheme = international ? "workbuddy-ai" : "workbuddy"
            return URL(string:scheme + "://chat/" + id)
        }
        if event.agent == "qoderwork" && event.metadata["desktop_session_id"] != nil { return URL(string:"qoder-work://chats/" + id) }
        switch bundle {
        case kimiCode:
            guard id.hasPrefix("session_") || UUID(uuidString:id) != nil else { return nil }
            return URL(string:"kimi-code://sessions/" + id)
        case codex: return UUID(uuidString: id) == nil ? nil : URL(string: "codex://threads/" + id)
        case claude:
            let mode = event.metadata.firstValue("claudeMode", "mode", "surface").lowercased()
            if ["chat", "conversation"].contains(mode), UUID(uuidString: id) != nil { return URL(string: "claude://claude.ai/chat/" + id) }
            // A local_* Desktop ID and local CLI UUID are not cloud/bridge links.
            // Fall through to the existing row rather than invoking a resume/import action.
            guard id.hasPrefix("session_") || id.hasPrefix("cse_") else { return nil }
            return URL(string: "claude://code/" + id)
        default: return nil
        }
    }

    static func hasEditorTerminalTarget(_ event: IslandEvent, bundle: String) -> Bool {
        guard editors[bundle] != nil, event.metadata["remote"]?.nonEmpty == nil, event.metadata["source"] != "ssh",
              bundle != cursor || cursorConversation(event) == nil else { return false }
        if TerminalNavigation.isTTY(event.metadata["tty"] ?? "") || (Int32(event.metadata["pid"] ?? "") ?? 0) > 1 { return true }
        return event.cwd.hasPrefix("/") && event.cwd != "/" && event.agent != "cursor"
    }

    static func editorURL(for event: IslandEvent, bundle: String, home: URL) -> URL? {
        guard let host = editors[bundle], hasEditorTerminalTarget(event, bundle: bundle) else { return nil }
        let folder = home.appendingPathComponent(host.folder).appendingPathComponent("extensions")
        let installed = LocalFile.directories(folder).contains { directory in
            directory.lastPathComponent.hasPrefix("island.terminal-focus-") && FileStamp(directory.appendingPathComponent("package.json")) != nil
        }
        guard installed else { return nil }
        let template = host.scheme + "://island.terminal-focus/jump?pid={pid}&tty={tty}&cwd={cwd}&session={session_id}"
        return JumpRule(file: folder, bundleIdentifier: bundle, template: template)?.url(for: event)
    }
}
