import Foundation
import IslandCore

public struct HookStatus: Identifiable, Equatable, Sendable {
    public let id: String
    public let agent: String
    public let name: String
    public let detected: Bool
    public let installed: Bool
    public let interactive: Bool
    public let conflict: Bool
    public let manual: Bool
    public let isEditor: Bool
    public let isCustom: Bool
    public let issues: [String]
    public let events: [String]
    public let missingEvents: [String]
    public let path: URL
    public let canApprove: Bool
    public let pluginActivated: Bool
}

struct HookDefinition: Sendable {
    enum Format: String, Sendable {
        case grouped, cursor, copilot, zcode, droid
        case kimi, deepseek, mistral
        case antigravity, kiro, opencode, pi, hermes, openclaw, amp, dsh, editor
        case manual
        var jsonFile: Bool { [.grouped,.cursor,.copilot,.zcode,.droid].contains(self) }
        var tomlFile: Bool { [.kimi,.deepseek,.mistral].contains(self) }
    }
    let id: String
    let agent: String
    let name: String
    let folder: String
    let file: String
    let format: Format
    let events: [String]
    let binaries: [String]
    let apps: [String]
    var customRoot: URL?

    var canApprove: Bool { ["claude","codex","copilot","zcode","qwen","codebuddy","qoder","qodercn","opencode"].contains(agent) }
    var isCustom: Bool { customRoot != nil }

    func folderURL(_ home: URL) -> URL { customRoot ?? home.appendingPathComponent(folder, isDirectory: true) }
    func url(_ home: URL) -> URL { folderURL(home).appendingPathComponent(file) }

    func fork(_ root: URL, id: String) -> HookDefinition {
        HookDefinition(id: id, agent: agent, name: name, folder: folder, file: file, format: format, events: events,
                       binaries: [], apps: [], customRoot: root)
    }

    func detected(paths: IntegrationPaths) -> Bool {
        if isCustom { return true }
        let fm = FileManager.default
        let real = paths.home.path == fm.homeDirectoryForCurrentUser.path
        if fm.fileExists(atPath: url(paths.home).path) { return true }
        let folders = [paths.home.appendingPathComponent(".local/bin"), paths.home.appendingPathComponent(".bun/bin"),
                       paths.home.appendingPathComponent(".npm-global/bin")] +
            (real ? ["/usr/local/bin","/opt/homebrew/bin","/usr/bin"].map { URL(fileURLWithPath: $0) } : [])
        if binaries.contains(where: { binary in folders.contains { fm.isExecutableFile(atPath: $0.appendingPathComponent(binary).path) } }) { return true }
        let applications = [paths.home.appendingPathComponent("Applications")] + (real ? [URL(fileURLWithPath: "/Applications")] : [])
        if apps.contains(where: { name in applications.contains { fm.fileExists(atPath: $0.appendingPathComponent(name + ".app").path) } }) { return true }
        guard !folder.isEmpty else { return false }
        if format == .editor { return fm.fileExists(atPath: folderURL(paths.home).appendingPathComponent("extensions").path) }
        if format == .antigravity { return fm.fileExists(atPath: paths.home.appendingPathComponent(".gemini/antigravity-cli").path) }
        return fm.fileExists(atPath: folderURL(paths.home).path)
    }
}

enum HookCatalog {
    static let forkable = ["claude","codex","grok","kimicode","hermes","qoder","qwen","codebuddy"]
    static let all: [HookDefinition] = {
        var list = [HookDefinition]()
        let standard = ["SessionStart","UserPromptSubmit","PreToolUse","PostToolUse","Stop","SessionEnd"]
        let plus = standard + ["PostToolUseFailure","StopFailure","SubagentStart","SubagentStop","PreCompact","PostCompact"]
        let detailed = plus + ["PermissionRequest","Notification","PermissionDenied"]
        func add(_ agent: String, _ name: String, _ folder: String, _ file: String, _ format: HookDefinition.Format,
                 _ events: [String], _ binaries: [String] = [], _ apps: [String] = [], id: String? = nil) {
            list.append(.init(id:id ?? agent, agent:agent, name:name, folder:folder, file:file, format:format,
                              events:events, binaries:binaries, apps:apps))
        }
        add("claude","Claude Code",".claude","settings.json",.grouped,
            detailed + ["TeammateIdle","Elicitation","ElicitationResult","Interrupt"], ["claude"], ["Claude"])
        add("codex","Codex",".codex","hooks.json",.grouped,
            standard + ["PermissionRequest","PreCompact","PostCompact","SubagentStart","SubagentStop","Interrupt"], ["codex"], ["Codex"])
        add("zcode","ZCode",".zcode","cli/config.json",.zcode,
            ["SessionStart","UserPromptSubmit","PreToolUse","PermissionRequest","PostToolUse","PostToolUseFailure","Stop"],["zcode"],["ZCode"])
        add("gemini","Gemini CLI",".gemini","settings.json",.grouped,
            ["SessionStart","BeforeAgent","BeforeTool","AfterTool","Notification","AfterAgent","SessionEnd"],["gemini"])
        add("antigravity","Antigravity",".gemini/config","plugins/island/hooks.json",.antigravity,
            ["SessionStart","PreInvocation","PreToolUse","PostToolUse","PostInvocation","Stop"],["agy"],["Antigravity","Antigravity IDE"])
        add("cursor","Cursor Agent",".cursor","hooks.json",.cursor,
            ["beforeSubmitPrompt","beforeShellExecution","beforeReadFile","beforeMCPExecution","afterShellExecution",
             "afterMCPExecution","afterFileEdit","afterAgentResponse","subagentStart","subagentStop","stop"],["cursor-agent","agent"],["Cursor"])
        add("trae","Trae",".trae","hooks.json",.grouped,standard + ["Notification"],["trae"],["Trae","TRAE"])
        add("trae","Trae CN",".trae-cn","hooks.json",.grouped,standard + ["Notification"],["trae-cn"],["Trae CN","TRAE CN"],id:"trae-cn")
        add("opencode","OpenCode",".config/opencode","plugins/island.js",.opencode,
            ["session.created","session.status","message.updated","tool.execute.before","tool.execute.after","permission.asked",
             "question.asked","session.idle","session.error","session.deleted"],["opencode"],["OpenCode"])
        add("mimocode","MiMoCode",".config/mimocode","plugins/island.js",.opencode,
            ["session.created","session.status","tool.execute.before","tool.execute.after","session.idle","session.error","session.deleted"],["mimocode"])
        add("droid","Factory Droid",".factory","hooks.json",.droid,
            standard + ["Notification","SubagentStop","PreCompact"],["droid"],["Droid","Factory"])
        add("devin","Devin",".config/devin","config.json",.grouped,standard + ["PostCompaction"],["devin"],["Devin"])
        add("qoder","Qoder",".qoder","settings.json",.grouped,plus + ["PermissionRequest","PermissionDenied"],["qodercli"],["Qoder"])
        add("qodercn","Qoder CN",".qoder-cn","settings.json",.grouped,plus + ["PermissionRequest"],["qodercli-cn"],["Qoder CN"])
        add("qoderwork","QoderWork",".qoderwork","settings.json",.grouped,
            standard + ["Notification","PermissionRequest","SubagentStart","SubagentStop"],["qoderwork"],["QoderWork"])
        add("qwen","Qwen Code",".qwen","settings.json",.grouped,detailed,["qwen"])
        add("qwenwork","QwenWork",".qwenwork","settings.json",.grouped,
            standard + ["Notification","PermissionRequest","PostToolUseFailure","SubagentStart","SubagentStop","PreCompact"],[],["QwenWork"])
        add("grok","Grok Build",".grok","hooks/island.json",.grouped,plus + ["Notification","PermissionDenied"],["grok"],["Grok"])
        add("kimicode","Kimi Code",".kimi-code","config.toml",.kimi,
            standard + ["PostToolUseFailure","PermissionRequest","PermissionResult","SubagentStart","SubagentStop","StopFailure","Interrupt"],
            ["kimi","kimi-code"],["Kimi Code"])
        add("kimi","Kimi",".kimi","config.toml",.kimi,standard + ["PermissionRequest","PermissionResult"],[],["Kimi"])
        add("deepseek","CodeWhale",".deepseek","config.toml",.deepseek,
            ["session_start","message_submit","tool_call_before","tool_call_after","on_error"],["deepseek","codewhale"])
        add("dsh","DeepSeek Harness",".dsh","cordis.patch.yml",.dsh,
            ["user/message","turn/start","assistant/message","tool/call","tool/result","turn/end"],["dsh"],["DeepSeek Harness"])
        add("mistralvibe","Mistral Vibe",".vibe","hooks.toml",.mistral,
            ["session_start","pre_agent","pre_tool","post_tool","notification","post_agent","session_end"],["vibe"])
        add("copilot","GitHub Copilot",".copilot","hooks/island.json",.copilot,
            ["sessionStart","userPromptSubmitted","preToolUse","postToolUse","postToolUseFailure","permissionRequest",
             "subagentStart","subagentStop","notification","agentStop","errorOccurred","sessionEnd"],["copilot"])
        add("codebuddy","CodeBuddy",".codebuddy","settings.json",.grouped,detailed,["codebuddy"],["CodeBuddy"])
        add("workbuddy","WorkBuddy",".workbuddy","settings.json",.manual,standard,["workbuddy"],["WorkBuddy"])
        add("doubaowork","Doubao Work",".doubao","",.manual,standard,[],["Doubao Work","豆包工作"])
        add("kiro","Kiro",".kiro","hooks/island.json",.kiro,standard.filter { $0 != "SessionEnd" },["kiro-cli"],["Kiro"])
        add("hermes","Hermes",".hermes","plugins/island/__init__.py",.hermes,
            ["on_session_start","on_session_end","pre_llm_call","on_tool_start","post_tool_call","post_llm_call","pre_approval_request","post_approval_response"],["hermes"])
        add("amp","Amp",".config/amp","plugins/island.ts",.amp,
            ["session.start","agent.start","tool.call","tool.result","agent.end"],["amp"])
        add("pi","Pi Agent",".pi/agent","extensions/island.ts",.pi,
            ["session_start","before_agent_start","tool_call","tool_result","agent_end","session_shutdown"],["pi"])
        add("ohmypi","Oh My Pi",".omp/agent","extensions/island.ts",.pi,
            ["session_start","before_agent_start","tool_call","tool_result","agent_end","session_shutdown"],["omp"])
        add("gajaecode","Gajae Code",".gjc","agent/extensions/island.ts",.pi,
            ["session_start","before_agent_start","tool_call","tool_result","agent_end","session_shutdown"],["gjc"])
        add("openclaw","OpenClaw",".openclaw","extensions/island/index.js",.openclaw,
            ["session_start","before_agent_start","before_tool_call","after_tool_call","agent_end","session_end"],["openclaw"],["OpenClaw"])
        for (id,name,folder,app) in [
            ("vscode", "VS Code", ".vscode", "Visual Studio Code"),
            ("vscode-insiders","VS Code Insiders",".vscode-insiders","Visual Studio Code - Insiders"),
            ("cursor-editor","Cursor",".cursor","Cursor"),
            ("antigravity-editor","Antigravity IDE",".antigravity-ide","Antigravity IDE"),
            ("windsurf","Windsurf",".windsurf","Windsurf"),
            ("trae-editor","Trae",".trae","Trae"),
            ("trae-cn-editor","Trae CN",".trae-cn","Trae CN"),
            ("vscode-oss","VSCodium",".vscode-oss","VSCodium")
        ] {
            add("vscodeagent",name,folder,"extensions/island.terminal-focus-1.0.0/package.json",.editor,["jump"],[],[app],id:id)
        }
        return list
    }()
}
