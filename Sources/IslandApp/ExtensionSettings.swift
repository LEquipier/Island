#if canImport(IslandIntegrations)
import SwiftUI
import IslandCore
import IslandIntegrations
import IslandMonitor
import IslandUsage

struct HostedSettings: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        VStack(alignment: .leading, spacing: 29) {
            SettingsGroup("") {
                HStack(spacing: 9) {
                    Image(systemName: "asterisk").font(.system(size: 16, weight: .bold)).foregroundStyle(.orange)
                    SwitchRow(
                        "Claude Desktop", $model.settings.claudeDesktop,
                        tr("对话与任务的状态和通知", "Chat and task status notifications"))
                }
                Divider()
                SwitchRow(
                    tr("桌面应用审批", "Desktop requests"), $model.settings.desktopInteraction,
                    tr(
                        "仅在辅助功能已授权、前台会话和原生请求完全匹配时，可在岛上答复。",
                        "Respond only when the frontmost native request and session can be matched using Accessibility."
                    ))
            }
            HostedPolicySettings(model: model)
        }
    }
}

private enum ExtensionType: String, Identifiable, CaseIterable {
    case agent, script, usage, jump
    var id: String { rawValue }
    var title: String {
        switch self {
        case .agent: return tr("自定义 Agent", "Custom agents")
        case .script: return tr("自定义脚本", "Custom scripts")
        case .usage: return tr("自定义用量来源", "Custom usage sources")
        case .jump: return tr("自定义跳转规则", "Custom jump rules")
        }
    }
    var symbol: String {
        switch self {
        case .agent: return "terminal.fill"
        case .script: return "curlybraces"
        case .usage: return "chart.bar"
        case .jump: return "arrow.up.right.square"
        }
    }
    var tint: Color {
        switch self {
        case .agent: return .cyan
        case .script: return .indigo
        case .usage: return .orange
        case .jump: return .teal
        }
    }
    var summary: String {
        switch self {
        case .agent: return tr("用一条命令把自己的工具接到灵动岛。", "Send activity from your own tools with one command.")
        case .script:
            return tr("清洗提示词，修改标题、项目名和跳转参数。", "Clean prompts and provide titles, project names and jump variables.")
        case .usage: return tr("连接 New API，或推送自定义余额和额度。", "Link a New API relay or send balances from a local script.")
        case .jump: return tr("通过 URL scheme 回到对应的会话或标签页。", "Open sessions and tabs with a custom URL scheme.")
        }
    }
    var docsFile: String {
        switch self {
        case .agent: return "custom-agents"
        case .script: return "custom-scripts"
        case .usage: return "custom-usage-sources"
        case .jump: return "custom-jump-rules"
        }
    }
    var prompt: String {
        let prefix =
            "I use Island, a local macOS application with CLI ~/.island/bin/island. Check ~/.island/bin/island --help and its local documentation first. "
        let suffix = " Use a sample payload to validate first. Get my approval before modifying any live configuration."
        switch self {
        case .agent: return CustomAgentsSettingsView.prompt()
        case .script:
            return prefix
                + "Write an stdin/stdout wrapper for this project. Preserve required fields and interactive decisions, set island.version = 1 and optional title, project, model and jump values. Pipe into ~/.island/bin/island --validate --source claude to validate."
                + suffix
        case .usage:
            return prefix
                + "Design a small local script that reports balances or limits using ~/.island/bin/island usage push --source custom.example --validate. Keep credentials out of the output."
                + suffix
        case .jump:
            return prefix
                + "Create a custom agent URL jump rule in ~/.island/integrations. Use a URL scheme supported by my terminal or editor and encode substitutions. Show me the rule before writing files."
                + suffix
        }
    }
}
struct ExtensionSettings: View {
    @ObservedObject var model: IslandModel
    @State private var detail: ExtensionType?
    @State private var copied: String?
    @State private var detected: [String] = []
    @State private var error = ""
    private var directory: URL { IslandPaths.root.appendingPathComponent("integrations") }
    var body: some View {
        SettingsGroup("") {
            Button {
                do {
                    try FileManager.default.createDirectory(
                        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    NSWorkspace.shared.open(directory)
                } catch { self.error = error.localizedDescription }
            } label: {
                HStack(spacing: 12) {
                    IconTile(icon: "folder", tint: .gray, size: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tr("扩展配置目录", "Integration directory")).fontWeight(.medium)
                        Text("~/.island/integrations").font(.system(size: 11, design: .monospaced)).foregroundStyle(
                            .secondary)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.right").foregroundStyle(.tertiary)
                }.padding(.vertical, 10).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        SettingsGroup(tr("已安装扩展", "Installed extensions")) {
            if detected.isEmpty {
                Text(
                    tr(
                        "尚未检测到自定义 Agent 或跳转配置，可使用下方提示词快速接入。",
                        "No custom agent manifests found. Use the prompts below to get started.")
                )
                .font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.vertical, 11)
            } else {
                ForEach(detected, id: \.self) { name in
                    PreferenceRow(name, icon: "doc.text") {
                        Button(tr("显示", "Reveal")) {
                            NSWorkspace.shared.activateFileViewerSelecting([directory.appendingPathComponent(name)])
                        }
                    }
                }
            }
        }
        SettingsGroup(tr("扩展 Island", "Extend Island")) {
            ForEach(ExtensionType.allCases) { kind in
                HStack(spacing: 12) {
                    Button {
                        open(kind)
                    } label: {
                        HStack(spacing: 12) {
                            IconTile(icon: kind.symbol, tint: kind.tint, size: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(kind.title).fontWeight(.medium)
                                Text(kind.summary).font(.system(size: 11)).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(kind.prompt, forType: .string)
                        copied = kind.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { if copied == kind.id { copied = nil } }
                    } label: {
                        Label(
                            copied == kind.id ? tr("已复制", "Copied") : tr("复制提示词", "Copy prompt"),
                            systemImage: copied == kind.id ? "checkmark" : "doc.on.doc")
                    }.buttonStyle(.borderless).font(.system(size: 11.5))
                }.padding(.vertical, 11)
                if kind != .jump { Divider() }
            }
        }
        if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        Color.clear.frame(height: 0)
            .sheet(item: $detail, onDismiss: scan) { item in
                VStack(spacing: 0) {
                    HStack {
                        Text(item.title).font(.title3.weight(.semibold))
                        Spacer()
                        Button(tr("完成", "Done")) { detail = nil }.keyboardShortcut(.defaultAction)
                    }.padding(18)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            switch item {
                            case .agent: CustomAgentsSettingsView()
                            case .script: ScriptSettings()
                            case .jump: JumpSettingsView()
                            case .usage: EmptyView()
                            }
                        }.padding(20)
                    }
                }.frame(width: 585, height: 560)
            }
            .onAppear {
                scan()
                if model.showJumpSettings {
                    model.showJumpSettings = false
                    detail = .jump
                }
            }
            .onChange(of: model.showJumpSettings) { _, requested in
                if requested {
                    model.showJumpSettings = false
                    detail = .jump
                }
            }
    }
    private func open(_ kind: ExtensionType) {
        if kind == .usage { model.selectedPage = .usage } else { detail = kind }
    }
    private func scan() {
        detected = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter {
            $0.hasSuffix(".json")
        }.sorted()
    }
}

private struct ScriptSettings: View {
    @State private var source = "claude"
    @State private var sample =
        #"{"session_id":"sample","hook_event_name":"UserPromptSubmit","prompt":"Tidy the release notes","island":{"version":1,"title":"Release","project":"desktop","jump":{"thread_id":"test"}}}"#
    @State private var validation = ""
    var body: some View {
        SettingsGroup(
            tr("包装现有 Hook", "Wrap a hook"),
            tr(
                "脚本接收标准输入的 JSON，处理后交给原命令。保留原参数，审批或问题必须原样返回最终输出。",
                "Read JSON from stdin, pass it to the original command with its arguments intact and return the decision unchanged."
            )
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("ISLAND_CUSTOM_HOOK=1 ~/bin/my-hook").font(.system(.caption, design: .monospaced)).textSelection(
                    .enabled)
                Text("~/.island/bin/island --source \(source)").font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }.padding(.vertical, 12)
        }
        SettingsGroup(tr("验证事件", "Validate an event")) {
            PreferenceRow(tr("来源", "Source")) { TextField("claude", text: $source).frame(width: 140) }
            TextEditor(text: $sample).font(.system(size: 11.5, design: .monospaced)).frame(height: 110)
            HStack {
                Text(tr("只验证 JSON，不运行脚本。", "Checks the JSON without executing scripts.")).font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(tr("验证", "Validate")) {
                    let result = HookPayload.validate(Data(sample.utf8), source: source)
                    if let data = try? JSONSerialization.data(
                        withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
                    {
                        validation = String(decoding: data, as: UTF8.self)
                    }
                }
            }.padding(.vertical, 10)
            if !validation.isEmpty {
                Text(validation).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).padding(
                    .bottom, 10)
            }
        }
    }
}
#endif
