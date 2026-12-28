import AppKit
import IslandCore
import SwiftUI

struct FilterSettings: View {
    @ObservedObject var model: IslandModel
    @State private var value = ""
    @State private var match = SessionFilter.Match.contains
    @State private var field = SessionFilter.Field.cwd
    @State private var presetOpen = false
    private var proposal: SessionFilter { SessionFilter(value, field: field, match: match) }
    private var matches: Int { model.coordinator.board.sessions.values.filter { proposal.matches($0) }.count }
    var body: some View {
        SettingsGroup(
            tr("内置过滤", "Built-in filters"),
            tr("过滤的会话仍可在原终端或应用中操作。", "Filtered sessions are still available in their original app.")
        ) {
            DisclosureGroup(isExpanded: $presetOpen) {
                ForEach(SilencePreset.allCases, id: \.self) { preset in
                    Divider()
                    SwitchRow(
                        preset.title,
                        Binding(
                            get: { model.settings.silence.contains(preset) },
                            set: { on in
                                if on {
                                    model.settings.silence.insert(preset)
                                } else {
                                    model.settings.silence.remove(preset)
                                }
                            }), preset.example)
                }
            } label: {
                Text(tr("已启用 \(model.settings.silence.count) 个预设", "\(model.settings.silence.count) presets enabled"))
            }.padding(.vertical, 11)
        }
        SettingsGroup(
            tr("自定义过滤", "Custom filters"),
            tr(
                "也可以右键点击会话卡片，添加对应的目录或首条提示词。",
                "You can also use a session’s context menu to add its folder or first prompt.")
        ) {
            ForEach(model.settings.filters) { rule in
                HStack(spacing: 9) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { rule.enabled },
                            set: { enabled in
                                if let n = model.settings.filters.firstIndex(where: { $0.id == rule.id }) {
                                    model.settings.filters[n].enabled = enabled
                                }
                            })
                    ).labelsHidden()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.value).font(.system(size: 12, design: .monospaced)).lineLimit(2).truncationMode(
                            .middle)
                        Text(description(rule)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        model.settings.filters.removeAll { $0.id == rule.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }.buttonStyle(.borderless)
                }.padding(.vertical, 9)
                Divider()
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Picker("", selection: $field) {
                        Text(tr("目录", "Folder")).tag(SessionFilter.Field.cwd)
                        Text(tr("首条提示词", "First prompt")).tag(SessionFilter.Field.prompt)
                    }.labelsHidden().pickerStyle(.segmented)
                    Picker("", selection: $match) {
                        Text(tr("包含", "Contains")).tag(SessionFilter.Match.contains)
                        Text(tr("前缀", "Starts with")).tag(SessionFilter.Match.prefix)
                        Text(tr("等于", "Equals")).tag(SessionFilter.Match.equals)
                    }.labelsHidden().fixedSize()
                }
                TextField(field == .cwd ? "/Projects/demo" : "## Memory Writing Agent", text: $value).textFieldStyle(
                    .roundedBorder
                ).onSubmit { add() }
                HStack {
                    Text(
                        value.isEmpty
                            ? tr("输入内容以预览命中数量", "Type to preview matching sessions")
                            : tr("命中 \(matches) 个会话", "\(matches) matches")
                    ).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(tr("添加规则", "Add filter")) { add() }.disabled(proposal.value.isEmpty)
                }
            }.padding(.vertical, 12)
        }
        if !model.coordinator.board.labels.archived.isEmpty {
            SettingsGroup(tr("已归档", "Archived")) {
                ForEach(model.coordinator.board.labels.archived.keys.sorted(), id: \.self) { key in
                    PreferenceRow(model.coordinator.board.sessions[key]?.title ?? key) {
                        Button(tr("恢复", "Restore")) { model.restoreOnBoard(key) }
                    }
                }
            }
        }
    }
    private func description(_ rule: SessionFilter) -> String {
        let title = rule.field == .cwd ? tr("目录", "Folder") : tr("提示词", "Prompt")
        let test =
            rule.match == .contains
            ? tr("包含", "contains") : rule.match == .prefix ? tr("前缀", "prefix") : tr("完全匹配", "equals")
        return title + " · " + test
    }
    private func add() {
        guard !proposal.value.isEmpty else { return }
        if !model.settings.filters.contains(where: {
            $0.field == field && $0.value == proposal.value && $0.match == match
        }) {
            model.settings.filters.append(proposal)
        }
        value = ""
    }
}

struct LabSettings: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        SettingsGroup("Claude Code") {
            SwitchRow(
                tr("使用 Claude Code 原生审批", "Use native Claude approvals"), $model.settings.nativeClaude,
                tr("审批交还终端，保留实时会话状态。", "Keep live status while handling permissions in the terminal."))
            Divider()
            SwitchRow(
                tr("AI 自动命名会话", "Suggest session titles"), $model.settings.aiNaming,
                tr(
                    "开启后，新完成的 Claude 会话会将首条提示词和末条回复的摘要交给本机 Codex CLI 生成标题。需要已登录，可能消耗额度。",
                    "New completed Claude sessions will send short excerpts to your configured Codex CLI for naming. Uses your quota."
                ))
        }
        SettingsGroup("Codex") {
            PreferenceRow(tr("Codex 需要审批时", "Approval requests")) {
                Picker("", selection: $model.settings.codexPolicy) {
                    Text(tr("跟随焦点", "Follow focus")).tag("focus")
                    Text(tr("仅通知", "Notify only")).tag("remind")
                    Text(tr("完全静默", "Silent")).tag("silent")
                }.labelsHidden()
            }
            Divider()
            SwitchRow(
                tr("在 Codex 应用中打开会话", "Open sessions in the Codex app"), $model.settings.codexAppJump,
                tr("无法定位原应用时，尝试返回 Codex 桌面版。", "Use Codex Desktop when the session host is unknown."))
        }
        SettingsGroup(tr("其他 CLI", "Other CLIs")) {
            PreferenceRow(tr("Cursor 审批", "Cursor approvals")) {
                Picker("", selection: $model.settings.cursorPolicy) {
                    Text(tr("自动检测", "Automatic")).tag("auto")
                    Text(tr("仅观察", "Observe only")).tag("never")
                }.labelsHidden()
            }
            Divider()
            PreferenceRow(tr("Kiro 等待提示", "Kiro approval hints")) {
                Picker("", selection: $model.settings.kiroHint) {
                    Text(tr("关闭", "Off")).tag(0)
                    ForEach([10, 20, 30, 60, 120], id: \.self) { i in Text("\(i) s").tag(i) }
                }.labelsHidden()
            }
        }
        SettingsGroup(tr("面板", "Panel")) {
            SwitchRow(tr("在面板中显示用量按钮", "Show a Usage button"), $model.settings.usageTab)
            Divider()
            SwitchRow(tr("支持直接点按和随航", "Touch and Sidecar taps"), $model.settings.directTaps)
            Divider()
            SwitchRow(
                tr("内存过高时重启", "Restart at high memory usage"), $model.settings.autoRestart,
                tr(
                    "连续数分钟超过限制且所有会话空闲才会重启。",
                    "Restarts only when all sessions are idle and memory stays high for several minutes."))
        }
    }
}

struct AboutSettings: View {
    @ObservedObject var model: IslandModel
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }
    var body: some View {
        VStack(spacing: 7) {
            Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 82, height: 82)
            Text("Island").font(.title2.weight(.bold))
            Text("v\(version) · macOS").font(.callout).foregroundStyle(.secondary)
            Text(tr("在刘海中查看 AI 会话，审批请求，回到工作窗口。", "Monitor AI sessions, review requests and jump back to work."))
                .font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity).padding(.vertical, 14)
        SettingsGroup(tr("本机版本", "Local build")) {
            PreferenceRow(tr("使用引导", "Getting started")) { Button(tr("重新播放", "Replay")) { model.presentGuide?() } }
            Divider()
            PreferenceRow(tr("数据目录", "Data folder"), "~/.island") {
                Button(tr("在访达中显示", "Show in Finder")) { NSWorkspace.shared.open(IslandPaths.root) }
            }
            Divider()
            PreferenceRow(
                tr("诊断报告", "Diagnostics"),
                tr(
                    "仅包含版本、事件计数和功能状态，不含对话、命令、账户或项目路径。",
                    "Includes versions, counts and feature status. Omits messages, commands, accounts and paths.")
            ) {
                Button(tr("导出…", "Export…")) { model.exportDiagnostics?() }
            }
        }
        SettingsGroup(tr("致谢", "Credits")) {
            PreferenceRow("Departure Mono", "Helena Zhang · SIL Open Font License 1.1") {
                Link(tr("字体主页", "Website"), destination: URL(string: "https://departuremono.com/")!)
            }
        }
        HStack {
            Spacer()
            Button(tr("退出 Island", "Quit Island")) { NSApp.terminate(nil) }
        }
    }
}

struct HostedPolicySettings: View {
    @ObservedObject var model: IslandModel
    private var apps: [String] {
        let observed = model.visible.compactMap { $0.event.metadata["hostBundleID"]?.nonempty }
        return Set(observed + Array(model.settings.hostedApps.keys)).sorted()
    }
    var body: some View {
        SettingsGroup(tr("托管 Agent 的 App", "Agent hosts")) {
            ForEach(apps, id: \.self) { bundle in
                PreferenceRow(
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)?.deletingPathExtension()
                        .lastPathComponent ?? bundle
                ) {
                    Picker(
                        "",
                        selection: Binding(
                            get: { model.settings.hostedApps[bundle] ?? .off },
                            set: { model.settings.hostedApps[bundle] = $0 })
                    ) {
                        ForEach(HostedPolicy.allCases, id: \.self) { p in Text(p.name).tag(p) }
                    }.labelsHidden()
                }
                Divider()
            }
            PreferenceRow(
                tr("指定应用", "Choose an app"),
                tr("单独设置由哪些应用处理审批和提问。", "Route permissions and questions for a specific host.")
            ) {
                Button(tr("添加…", "Add…")) {
                    let p = NSOpenPanel()
                    p.allowedContentTypes = [.application]
                    p.directoryURL = URL(fileURLWithPath: "/Applications")
                    p.allowsMultipleSelection = false
                    if p.runModal() == .OK, let url = p.url, let id = Bundle(url: url)?.bundleIdentifier {
                        model.settings.hostedApps[id] = HostedPolicy.native
                    }
                }
            }
        }
    }
}
