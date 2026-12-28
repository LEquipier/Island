import AppKit
import ApplicationServices
import SwiftUI
import UniformTypeIdentifiers
import IslandCore

private struct GhosttyPreferences: Codable, Equatable {
    var enabled = false
    var format = "project"
    static func load(root: URL) -> Self {
        guard let data = LocalFile.read(root.appendingPathComponent("ghostty-title.json"), limit: 8192),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }
}

public struct JumpSettingsView: View {
    public let root: URL
    @State private var settings: JumpPreferences
    @State private var ghostty: GhosttyPreferences
    @State private var trusted = AXIsProcessTrusted()
    @State private var rules: [JumpRule]
    @State private var addingRule = false
    @State private var kittyStatus: KittyJumpConfiguration.Status = .unavailable
    @State private var reviewingKitty = false
    @State private var notice = ""
    @State private var newName = ""
    @State private var newID = ""
    @State private var newTemplate = ""
    @State private var ruleError = ""

    public init(root: URL = IslandPaths.root) {
        self.root = root
        _settings = State(initialValue: JumpPreferences.load(root: root))
        _ghostty = State(initialValue: GhosttyPreferences.load(root: root))
        _rules = State(initialValue: JumpRule.load(root: root))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 21) {
            group(IslandText.t("精确跳转", "Precise navigation"), foot: IslandText.t(
                "无法确认目标时只激活原应用。远程会话不会使用远端进程号定位本机任务。",
                "If the target is ambiguous, only its app comes forward. Remote process IDs never target local commands.")) {
                toggle(IslandText.t("定位窗口和标签页", "Find windows and tabs"), detail: IslandText.t(
                    "使用辅助功能匹配 Orca、编辑器和桌面应用中的会话。", "Use Accessibility to locate sessions in Orca, editors and desktop apps."), value: $settings.accessibility)
                if settings.accessibility && !trusted {
                    Divider()
                    line(IslandText.t("辅助功能尚未授权", "Accessibility is off")) {
                        Button(IslandText.t("打开系统设置", "Open Settings")) { openSettings("Accessibility") }
                    }
                }
                Divider()
                toggle(IslandText.t("终端和浏览器自动化", "Terminal and browser automation"), detail: IslandText.t(
                    "首次跳转到终端、iTerm2、Ghostty 或浏览器时，macOS 可能会请求授权。",
                    "macOS may ask for permission the first time you jump to Terminal, iTerm2, Ghostty or a browser."), value: $settings.automation)
                Divider()
                toggle(IslandText.t("使用编辑器扩展", "Use editor extensions"), detail: IslandText.t(
                    "通过已安装的 Island 终端扩展定位 VS Code、Cursor 等应用中的分屏。",
                    "Use the installed Island extension to select terminal panes in VS Code, Cursor and other editors."), value: $settings.extensions)
                Divider()
                toggle(IslandText.t("定位终端分屏", "Focus multiplexer panes"), detail: "tmux · Zellij · Herdr", value: $settings.multiplexers)
            }
            group(IslandText.t("终端", "Terminal")) {
                toggle(IslandText.t("切换 Warp 标签页", "Switch Warp tabs"), detail: IslandText.t(
                    "使用会话标识定位标签页。关闭后只切换应用。", "Use the session ID to select a tab. Turn off to activate Warp only."),
                    value: $settings.warpTabs)
                Divider()
                line(IslandText.t("定位 Kitty 分屏", "Focus Kitty panes"), detail: IslandText.t(
                    "手动检查本地套接字设置。", "Review the local socket configuration.")) {
                    Button(IslandText.t("检查…", "Review…")) {
                        kittyStatus = kittyConfiguration?.status() ?? .unavailable
                        reviewingKitty = true
                    }
                }
                Divider()
                toggle(IslandText.t("定制 Ghostty 标题以精确跳转", "Customize Ghostty titles"), detail: IslandText.t(
                    "仅已连接的 Hook 会在本地会话标题末尾添加短标记。", "Connected hooks append a short identifier to the local session title."), value: $ghostty.enabled)
                if ghostty.enabled {
                    Divider()
                    line(IslandText.t("标题格式", "Title format")) {
                        Picker("", selection: $ghostty.format) {
                            Text(IslandText.t("项目", "Project")).tag("project")
                            Text(IslandText.t("提示词", "Prompt")).tag("prompt")
                            Text(IslandText.t("项目 + 提示词", "Project + Prompt")).tag("projectAndPrompt")
                        }.labelsHidden().frame(width: 172)
                    }
                    Text(ghosttyExample)
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).padding(.bottom, 10)
                }
            }
            group(IslandText.t("自定义跳转规则", "Custom jump rules"), foot: IslandText.t(
                "根据应用标识符匹配 URL 规则。自定义规则优先于内置跳转方式。",
                "URL rules match an app’s bundle identifier and take precedence over built-in navigation.")) {
                toggle(IslandText.t("启用自定义规则", "Enable custom rules"), value: $settings.customRules)
                ForEach(rules) { rule in
                    Divider()
                    line(rule.displayName, detail: rule.bundleIdentifier) {
                        Button(IslandText.t("在访达中显示", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([rule.file]) }
                    }
                }
                Divider()
                HStack(spacing: 8) {
                    Button { addingRule = true } label: { Label(IslandText.t("添加规则", "Add Rule"), systemImage: "plus") }
                    Button(IslandText.t("打开文件夹", "Open Folder")) { revealRules() }
                    Spacer()
                    Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                        .help(IslandText.t("重新载入", "Reload"))
                }.padding(.vertical, 10)
            }
            if !notice.isEmpty {
                Text(notice).font(.system(size: 11.5)).foregroundStyle(.orange)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
        .onChange(of: settings) { _, value in save(value, as: "jump-settings.json") }
        .onChange(of: ghostty) { _, value in save(value, as: "ghostty-title.json") }
        .sheet(isPresented: $addingRule) { ruleEditor }
        .sheet(isPresented: $reviewingKitty) { kittyReview }
    }

    private var kittyConfiguration: KittyJumpConfiguration? {
        guard root.lastPathComponent == ".island" else { return nil }
        return KittyJumpConfiguration(home: root.deletingLastPathComponent())
    }

    private var kittyReview: some View {
        VStack(alignment: .leading, spacing: 13) {
            Label(IslandText.t("Kitty 分屏跳转", "Kitty pane navigation"), systemImage: "rectangle.split.2x1")
                .font(.title3.weight(.semibold))
            Text("~/.config/kitty/kitty.conf").font(.system(.body, design: .monospaced)).textSelection(.enabled)
            switch kittyStatus {
            case .unavailable:
                Text(IslandText.t("未找到可用的默认配置文件。自定义路径请按 Kitty 文档手动设置。",
                                  "No supported default file was found. For custom paths, follow Kitty’s instructions."))
            case .manual:
                Text(IslandText.t("检测到已有设置、外部配置或不兼容的文件权限。Island 将保留原文件。",
                                  "Existing settings, includes or file permissions require manual review. Island will leave the file unchanged."))
            case .available, .managed:
                Text(KittyJumpConfiguration.lines)
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                if case .available = kittyStatus {
                    Text(IslandText.t(
                        "将把以上配置追加到文件末尾。能访问此套接字的本地程序也可以读取终端内容和执行命令。仅在信任本机程序时开启。",
                        "These lines will be appended. Other local programs with access to this socket can read terminal content and run commands. Enable only if you trust those programs."))
                        .foregroundStyle(.orange)
                } else {
                    Text(IslandText.t("该文件末尾有 Island 添加的配置。撤销仅移除这段配置。",
                                      "Island’s configuration is at the end of this file. Undo removes only this block."))
                }
                Text(IslandText.t("更改后请完全退出并重新打开 Kitty。", "Quit and reopen Kitty after changing this setting."))
            }
            HStack {
                Link(IslandText.t("Kitty 文档", "Kitty documentation"),
                     destination: URL(string: "https://sw.kovidgoyal.net/kitty/conf/#opt-kitty.allow_remote_control")!)
                Spacer()
                Button(IslandText.t("关闭", "Close")) { reviewingKitty = false }.keyboardShortcut(.cancelAction)
                switch kittyStatus {
                case .available: Button(IslandText.t("追加配置", "Append Settings")) { applyKittyChange() }
                case .managed: Button(IslandText.t("撤销配置", "Undo Settings")) { applyKittyChange() }
                default: EmptyView()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true).frame(width: 432, alignment: .leading).padding(20)
    }

    private func applyKittyChange() {
        guard let kittyConfiguration else { return }
        do {
            try kittyConfiguration.apply(kittyStatus, confirmed: true)
            notice = IslandText.t("已更新配置。请完全退出并重新打开 Kitty。", "Configuration updated. Quit and reopen Kitty.")
        } catch { notice = error.localizedDescription }
        reviewingKitty = false
    }

    private var ghosttyExample: String {
        let prompt = IslandText.t("整理测试用例", "Organize tests")
        let project = "workspace"
        let label = ghostty.format == "prompt" ? prompt : (ghostty.format == "project" ? project : project + " · " + prompt)
        return label + " [I-a7b923d1]"
    }

    @ViewBuilder private func group<Content: View>(_ title: String, foot: String = "", @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 13, weight: .semibold)).padding(.leading, 1)
            VStack(alignment: .leading, spacing: 0) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 13)
                .background(.primary.opacity(0.033), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.085)))
            if !foot.isEmpty {
                Text(foot).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 2)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func line<Content: View>(_ title: String, detail: String = "", @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if !detail.isEmpty {
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 3)
            content().fixedSize(horizontal: true, vertical: false)
        }.frame(minHeight: 24).padding(.vertical, 9)
    }

    @ViewBuilder private func toggle(_ title: String, detail: String = "", value: Binding<Bool>) -> some View {
        line(title, detail: detail) {
            Toggle(title, isOn: value).toggleStyle(.switch).labelsHidden().controlSize(.small).accessibilityLabel(title)
        }
    }

    private var ruleEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(IslandText.t("添加跳转规则", "Add a jump rule")).font(.title2.bold())
            HStack {
                TextField(IslandText.t("应用名称", "App name"), text: $newName)
                Button(IslandText.t("选取应用…", "Choose App…")) { chooseApp() }
            }
            TextField(IslandText.t("应用标识符", "Bundle identifier"), text: $newID)
                .font(.system(.body, design: .monospaced))
            TextField(IslandText.t("URL 模板", "URL template"), text: $newTemplate, axis: .vertical)
                .lineLimit(2...5).font(.system(.body, design: .monospaced))
            Text("myterm://focus?session={session_id}&tty={tty}&pid={pid}&cwd={cwd}")
                .textSelection(.enabled).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            Text(IslandText.t("变量按 URL 查询值编码。仅填写目标应用已注册的 URL scheme。",
                              "Variables are URL encoded. Use a scheme registered by the target app."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !ruleError.isEmpty { Text(ruleError).foregroundStyle(.orange).font(.callout) }
            HStack {
                Spacer()
                Button(IslandText.t("取消", "Cancel")) { addingRule = false; ruleError = "" }.keyboardShortcut(.cancelAction)
                Button(IslandText.t("添加", "Add")) { addRule() }
                    .disabled(newID.trimmed.isEmpty || newTemplate.trimmed.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.textFieldStyle(.roundedBorder).frame(width: 415).padding(22)
    }

    private func openSettings(_ privacy: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + privacy) {
            NSWorkspace.shared.open(url)
        }
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return }
        newName = url.deletingPathExtension().lastPathComponent
        newID = id
        if let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [Object],
           let scheme = (types.first?["CFBundleURLSchemes"] as? [String])?.first {
            newTemplate = scheme + "://focus?session={session_id}&tty={tty}&pid={pid}&cwd={cwd}"
        } else {
            newTemplate = ""
            ruleError = IslandText.t("此应用未声明 URL scheme。", "No URL scheme is declared by this app.")
        }
    }

    private func addRule() {
        guard !rules.contains(where: { $0.bundleIdentifier == newID.trimmed }) else {
            ruleError = IslandText.t("此应用已有规则，请在访达中编辑原文件。", "A rule already exists. Edit its file in Finder.")
            return
        }
        do {
            _ = try JumpRule.create(root: root, name: newName.trimmed, bundle: newID.trimmed, template: newTemplate.trimmed)
            addingRule = false
            newName = ""; newID = ""; newTemplate = ""; ruleError = ""
            reload()
        } catch { ruleError = error.localizedDescription }
    }

    private func reload() {
        trusted = AXIsProcessTrusted()
        rules = JumpRule.load(root: root)
    }

    private func revealRules() {
        let directory = root.appendingPathComponent("integrations")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            NSWorkspace.shared.open(directory)
        } catch { notice = error.localizedDescription }
    }

    private func save<T: Encodable>(_ value: T, as file: String) {
        do {
            try JumpPreferences.save(value, root: root, file: file)
            notice = ""
        } catch { notice = error.localizedDescription }
    }
}
