import AppKit
import IslandCore
import SwiftUI

public struct RemoteSettingsView: View {
    @ObservedObject private var center: RemoteCenter
    @State private var draft: RemoteHost?
    @State private var removal: RemoteHost?
    @State private var forget = false
    @State private var docker = false
    @State private var manual = false
    public init(center: RemoteCenter) { self.center = center }
    public var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            group(rt("主机", "Hosts")) {
                if center.hosts.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "globe")
                        Text(rt("尚未配置任何主机", "No hosts configured"))
                        Spacer()
                    }.font(.system(size: 12.5)).foregroundStyle(.secondary).frame(minHeight: 36)
                    Divider()
                }
                ForEach(center.hosts) { host in
                    hostLine(host)
                    Divider()
                }
                Button {
                    draft = RemoteHost()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "plus.circle.fill")
                        Text(rt("添加主机…", "Add host…"))
                        Spacer()
                    }
                    .foregroundStyle(.secondary).frame(minHeight: 36).contentShape(Rectangle())
                }.buttonStyle(.plain)
            } footer: {
                Text(
                    rt(
                        "需要 SSH 公钥认证，或用于 MFA 的活跃 ControlMaster 会话。首次连接请在终端验证主机身份。",
                        "Requires public key authentication or a ControlMaster session for MFA. Verify a new host from your terminal first."
                    ))
            }
            group(rt("连接", "Connection")) {
                HStack {
                    Text(rt("隧道类型", "Transport"))
                    Spacer()
                    Text(rt("SSH 标准输入输出", "SSH stdio")).foregroundStyle(.secondary).font(
                        .system(size: 12, design: .monospaced))
                }.frame(height: 40)
            } footer: {
                Text(
                    rt(
                        "每台主机独立连接。断开时撤销待处理请求，未作决定的操作回到原终端。",
                        "Each host uses its own connection. Disconnecting returns pending decisions to the remote client."
                    ))
            }
            group(rt("指南", "Guides")) {
                DisclosureGroup(isExpanded: $docker) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(
                            rt(
                                "输入正在运行的容器名称。远端容器需先填写 SSH 地址，并在主机上安装 Docker CLI。重建容器后请重新配置。",
                                "Use the name of a running container. For remote Docker, enter the SSH host as well. Set up again after a rebuild."
                            ))
                        HStack {
                            Button(rt("这台 Mac", "This Mac")) {
                                var h = RemoteHost()
                                h.host = "local-docker"
                                h.container = ""
                                draft = h
                            }
                            Button(rt("SSH 服务器", "SSH server")) {
                                var h = RemoteHost()
                                h.container = ""
                                draft = h
                            }
                        }
                    }.padding(.bottom, 12)
                } label: {
                    Label(rt("Docker 容器", "Docker containers"), systemImage: "cube").frame(height: 44)
                }
                Divider()
                DisclosureGroup(isExpanded: $manual) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(
                            rt(
                                "安装包内含六种系统和架构的远端助手，部署时直接通过 SSH 发送，无需远端联网。也可从主机菜单复制手动上传命令。",
                                "Six remote helper builds ship inside Island. Upload uses your SSH connection without an internet download. A manual command is available from each host menu."
                            ))
                        Button(rt("查看远端助手", "Show remote helpers")) { NSWorkspace.shared.open(center.bundle.folder) }
                        Text(
                            rt(
                                "首次安装后，如 Codex 请求信任，请在对应主机运行 /hooks，检查并确认 Island 的命令。",
                                "If Codex asks to trust a hook, run /hooks on the host and check the Island commands."))
                    }.font(.callout).padding(.bottom, 12)
                } label: {
                    Label(rt("手动安装（离线 / 隔离网络）", "Manual installation (offline)"), systemImage: "shield").frame(
                        height: 44)
                }
            } footer: {
                EmptyView()
            }
            if !center.message.isEmpty { Text(center.message).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .sheet(item: $draft) { host in HostEditor(center: center, original: host) }
        .alert(
            forget ? rt("删除主机？", "Delete host?") : rt("移除远程配置？", "Remove setup?"),
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal
        ) { host in
            Button(rt("取消", "Cancel"), role: .cancel) {}
            Button(rt("移除", "Remove"), role: .destructive) { Task { await center.remove(host, forget: forget) } }
        } message: { h in
            Text(
                rt(
                    "只移除 \(h.label) 上由 Island 安装的 Hook 和助手。",
                    "Remove hooks and helper installed by Island on \(h.label)."))
        }
    }
    @ViewBuilder private func hostLine(_ h: RemoteHost) -> some View {
        let status = center.state(h)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                Image(systemName: h.container == nil ? "globe" : "cube")
                VStack(alignment: .leading, spacing: 3) {
                    Text(h.label).fontWeight(.medium).lineLimit(1)
                    HStack(spacing: 5) {
                        Circle().fill(status.color).frame(width: 6, height: 6)
                        Text(status.description)
                        if case .online(let date) = status { Text(date, style: .timer).monospacedDigit() }
                        if h.configured { Text("· \(h.selected.count) Agents") }
                    }.foregroundStyle(.secondary).font(.caption)
                }
                Spacer()
                if status.busy {
                    ProgressView().controlSize(.small)
                } else if h.configured {
                    Button("Agents") { draft = h }.controlSize(.small)
                    Toggle(
                        rt("连接", "Connect"),
                        isOn: Binding(
                            get: { h.connected }, set: { v in if v { center.connect(h) } else { center.disconnect(h) } }
                        )
                    )
                    .labelsHidden().controlSize(.mini).toggleStyle(.switch)
                } else {
                    Button(rt("配置…", "Set up…")) { draft = h }
                }
                Menu {
                    Button(rt("编辑…", "Edit…")) { draft = h }
                    if h.configured {
                        Button(rt("重新配置", "Configure again")) { draft = h }
                        Button(rt("重新连接", "Reconnect")) { center.connect(h) }
                        if h.container == nil {
                            Button(rt("复制带跳转的 SSH 登录命令", "Copy SSH login with tab tracking")) {
                                let command = "~/.island/bin/island ssh " + h.id.uuidString
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(command, forType: .string)
                                center.message = rt(
                                    "已复制。在本机终端运行，之后可从卡片跳回这个标签页。",
                                    "Copied. Run it from a terminal to enable jump-back to this tab.")
                            }
                        }
                        Button(rt("复制上传命令", "Copy upload command")) {
                            let script = center.manualUpload(h)
                            if !script.isEmpty {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(script, forType: .string)
                            }
                        }
                    }
                    if h.hasRemoteSetup {
                        Divider()
                        Button(rt("移除远程配置…", "Remove setup…"), role: .destructive) {
                            forget = false
                            removal = h
                        }
                    }
                    Button(rt("删除主机…", "Delete host…"), role: .destructive) {
                        forget = true
                        removal = h
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(status.busy)
            }
            if !status.problem.isEmpty {
                Text(status.problem).font(.caption).foregroundStyle(.orange).textSelection(.enabled).fixedSize(
                    horizontal: false, vertical: true)
            }
        }.padding(.vertical, 10)
    }
    private func group<C: View, F: View>(_ title: String, @ViewBuilder content: () -> C, @ViewBuilder footer: () -> F)
        -> some View
    {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 13, weight: .semibold)).padding(.leading, 10)
            VStack(alignment: .leading, spacing: 0) { content() }.padding(.horizontal, 10)
                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            footer().padding(.horizontal, 10).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
        }
    }
}

private struct HostEditor: View {
    @ObservedObject var center: RemoteCenter
    @Environment(\.dismiss) private var dismiss
    @State private var host: RemoteHost
    @State private var address: String
    @State private var codexDirs: String
    @State private var stage = 0
    @State private var advanced = false
    @State private var pending = false
    @State private var error = ""
    init(center: RemoteCenter, original: RemoteHost) {
        self.center = center
        _host = State(initialValue: original)
        _address = State(initialValue: original.formAddress)
        _codexDirs = State(initialValue: original.codexHomes.joined(separator: "\n"))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(stage == 0 ? rt("配置 SSH 主机", "Set up an SSH host") : rt("选择要连接的 Agent", "Choose agents")).font(
                .title2.weight(.semibold))
            if stage == 0 { connection } else { agents }
            if !error.isEmpty {
                Text(error).foregroundStyle(.orange).font(.callout).textSelection(.enabled).fixedSize(
                    horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button(rt("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                if stage == 0 {
                    Button(rt("仅保存主机", "Save for later")) { saveOnly() }
                } else {
                    Button(rt("上一步", "Back")) { stage = 0 }
                }
                Spacer()
                if pending { ProgressView().controlSize(.small) }
                Button(stage == 0 ? rt("继续", "Continue") : rt("配置", "Set up")) { advance() }.keyboardShortcut(
                    .defaultAction)
            }.disabled(pending)
        }.padding(22).frame(width: 520).interactiveDismissDisabled(pending)
    }
    private var connection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text(rt("主机", "Host"))
                    TextField("user@server:22", text: $address).disabled(host.host == "local-docker" || host.hasRemoteSetup)
                }
                if host.container != nil {
                    GridRow {
                        Text(rt("容器", "Container"))
                        TextField(
                            "dev-container", text: Binding(get: { host.container ?? "" }, set: { host.container = $0 })
                        ).disabled(host.hasRemoteSetup)
                    }
                }
                GridRow {
                    Text(rt("别名", "Alias"))
                    TextField(rt("可选显示名称", "Optional label"), text: $host.alias)
                }
            }
            if host.host != "local-docker" {
                DisclosureGroup(rt("高级连接", "Advanced"), isExpanded: $advanced) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField(rt("跳板机（可选）", "Jump host (optional)"), text: $host.proxy).disabled(host.hasRemoteSetup)
                        HStack {
                            TextField(rt("SSH 密钥路径（可选）", "SSH key path (optional)"), text: $host.identity)
                            Button(rt("选择…", "Choose…")) {
                                let p = NSOpenPanel()
                                p.allowsMultipleSelection = false
                                p.showsHiddenFiles = true
                                if p.runModal() == .OK, let url = p.url { host.identity = url.path }
                            }
                        }
                        Text(
                            rt(
                                "其他连接参数可通过 ~/.ssh/config 中的主机别名设置。",
                                "Use a host alias in ~/.ssh/config for other SSH options.")
                        ).font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 6)
                }
            }
            Toggle(rt("仅手动连接", "Connect manually"), isOn: $host.manual)
            Toggle(rt("保持远端 Hook 自动更新", "Keep remote hooks up to date"), isOn: $host.autoUpdate)
            Text(
                rt(
                    "继续将只读检测系统和已安装的工具。点击“配置”才会在目标上安装助手和选中的 Hook。",
                    "Continue checks the OS and installed tools. Only Set up writes the helper and selected hooks.")
            ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.disabled(pending)
    }
    private var agents: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(host.label + " · " + host.platform).font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    let keys = center.templates.keys.sorted {
                        let a = host.detected.contains($0)
                        let b = host.detected.contains($1)
                        return a == b ? $0 < $1 : a
                    }
                    ForEach(keys, id: \.self) { key in
                        HStack {
                            Toggle(
                                center.templates[key]?.name ?? key,
                                isOn: Binding(
                                    get: { host.selected.contains(key) },
                                    set: { v in
                                        host.selected.removeAll { $0 == key }
                                        if v { host.selected.append(key) }
                                    }))
                            Spacer()
                            if host.detected.contains(key) {
                                Text(rt("已检测到", "Detected")).font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.horizontal, 5)
                    }
                }
            }.frame(height: 228)
            if host.selected.contains("codex") {
                DisclosureGroup(rt("附加 Codex 目录", "Extra Codex directories")) {
                    TextEditor(text: $codexDirs).frame(height: 54).font(.system(size: 12, design: .monospaced))
                    Text(
                        rt(
                            "默认包含 ~/.codex。附加目录使用远端主目录中的绝对路径，每行一个。",
                            "Includes ~/.codex. Add one absolute directory per line under the remote home.")
                    ).font(.caption).foregroundStyle(.secondary)
                }
            }
            Toggle(rt("只接收状态，审批留在终端", "Observe only. Handle decisions in the terminal."), isOn: $host.observeOnly)
            Toggle(
                rt("同步 Hook 或日志提供的 Claude 和 Codex 额度", "Include Claude and Codex limits reported by hooks or logs"),
                isOn: $host.remoteUsage)
            Text(
                rt(
                    "已选 \(host.selected.count) 项。取消勾选上次连接的工具会移除它的 Island 配置。",
                    "\(host.selected.count) selected. Deselecting previously connected tools removes their Island hooks."
                )
            ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.disabled(pending)
    }
    private func saveOnly() {
        do {
            var h = try RemoteHost.parse(address, base: host)
            h.connected = false
            try center.validate(h)
            if host.configured { center.disconnect(host) }
            try center.save(h)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
    private func advance() {
        pending = true
        error = ""
        Task { @MainActor in
            defer { pending = false }
            do {
                if stage == 0 {
                    host = try await center.probe(RemoteHost.parse(address, base: host))
                    stage = 1
                } else {
                    host.codexHomes = codexDirs.split(whereSeparator: \.isNewline).map {
                        $0.trimmingCharacters(in: .whitespaces)
                    }.filter { !$0.isEmpty }
                    try await center.deploy(host, connectAfter: !host.manual)
                    dismiss()
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}
