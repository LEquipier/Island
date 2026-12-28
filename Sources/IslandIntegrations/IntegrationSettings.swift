import AppKit
import IslandCore
import SwiftUI

private func tr(_ cn: String, _ en: String) -> String { IslandText.t(cn,en) }

struct IntegrationGroup<Content: View>: View {
    let title: String
    let caption: String
    @ViewBuilder let content: () -> Content
    init(_ title: String, _ caption: String = "", @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.caption = caption
        self.content = content
    }
    var body: some View {
        VStack(alignment:.leading,spacing:9) {
            if !title.isEmpty { Text(title).font(.system(size:13,weight:.semibold)).padding(.leading,10) }
            VStack(alignment:.leading,spacing:0) { content() }
                .frame(maxWidth:.infinity,alignment:.leading)
                .padding(.horizontal,10)
                .background(.primary.opacity(0.038),in:RoundedRectangle(cornerRadius:13))
            if !caption.isEmpty {
                Text(caption).font(.system(size:11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true).padding(.horizontal,10)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

struct IntegrationRow<Accessory: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let accessory: () -> Accessory
    init(_ title: String, _ subtitle: String = "", @ViewBuilder accessory: @escaping () -> Accessory) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory
    }
    var body: some View {
        HStack(alignment:.center,spacing:11) {
            VStack(alignment:.leading,spacing:2) {
                Text(title).font(.system(size:12.5,weight:.medium))
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size:11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }
            Spacer(minLength:4)
            accessory().fixedSize(horizontal:true,vertical:false)
        }.padding(.vertical,7).frame(minHeight:subtitle.isEmpty ? 36 : 52)
    }
}

private struct IntegrationIcon: View {
    let entry: HookStatus
    private var app: NSImage? {
        let candidates = HookCatalog.all.first(where: { $0.id == entry.id })?.apps ?? []
        for name in candidates {
            let path = "/Applications/" + name + ".app"
            if FileManager.default.fileExists(atPath:path) { return NSWorkspace.shared.icon(forFile:path) }
        }
        return nil
    }
    private var tint: Color {
        switch entry.agent {
        case "claude","hermes","mistralvibe": return .orange
        case "codex","gemini","dsh","deepseek","qoder": return .blue
        case "cursor","opencode","grok": return .secondary
        case "vscodeagent","pi": return .indigo
        default: return .teal
        }
    }
    var body: some View {
        if let app { Image(nsImage:app).resizable().frame(width:17,height:17) }
        else {
            Text(entry.name.prefix(1)).font(.system(size:11,weight:.semibold,design:.rounded))
                .foregroundStyle(tint).frame(width:17,height:17)
                .background(tint.opacity(0.12),in:RoundedRectangle(cornerRadius:6))
                .frame(width:17,height:17)
        }
    }
}

@MainActor private final class IntegrationSettingsModel: ObservableObject {
    @Published var rows = [HookStatus]()
    @Published var error = ""
    @Published var automatic = false
    @Published var running = false
    @Published var notice = ""
    let manager: HookManager
    init(_ manager: HookManager) { self.manager = manager }

    func perform(_ success: String = "", action: @escaping @Sendable (HookManager) throws -> Void = { _ in }) {
        guard !running else { return }
        running = true
        notice = ""
        error = ""
        let manager = manager
        Task {
            let result = await Task.detached(priority:.userInitiated) {
                var failure = ""
                do { try action(manager) }
                catch { failure = error.localizedDescription }
                return (manager.statuses(),manager.automatic,failure)
            }.value
            rows = result.0
            automatic = result.1
            error = result.2
            notice = error.isEmpty ? success : ""
            running = false
        }
    }

    func install(_ row: HookStatus, observeOnly: Bool = false) {
        perform(tr("已写入配置。新会话生效。", "Configuration saved. Start a new session.")) {
            try $0.install(row.id,observeOnly:observeOnly)
        }
    }

    func chooseDirectory(_ definition: HookDefinition) {
        let panel = NSOpenPanel()
        panel.title = tr("添加配置目录","Add configuration directory") + " · " + definition.name
        panel.message = tr("选择包含以下配置的目录","Select the directory containing") + " " + definition.file
        panel.prompt = tr("添加","Add")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = manager.home
        if panel.runModal() == .OK, let url = panel.url {
            perform(tr("已添加目录，打开开关后写入 Hook。","Directory added. Turn it on to install hooks.")) { manager in
                try manager.addConfiguration(definition.id,directory:url)
            }
        }
    }
}

public struct IntegrationSettingsView: View {
    @StateObject private var model: IntegrationSettingsModel
    @State private var revealOther = false
    @State private var revealEditors = false
    private let hostedApps: (() -> AnyView)?
    @State private var pendingConflict: HookStatus?
    @State private var pendingDeletion: HookStatus?
    @State private var codexReview: HookStatus?
    @State private var pluginRequest: HookStatus?
    @State private var pluginAction: HostPluginAction = .enable
    @State private var details: HookStatus?
    @State private var showAutomaticWarning = false
    @Environment(\.locale) private var locale

    @MainActor public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, helperURL: URL? = nil, hostedApps: (() -> AnyView)? = nil) {
        self.hostedApps = hostedApps
        _model = StateObject(wrappedValue: IntegrationSettingsModel(HookManager(home:home,helperURL:helperURL)))
    }
    @MainActor public init(manager: HookManager, hostedApps: (() -> AnyView)? = nil) {
        self.hostedApps = hostedApps
        _model = StateObject(wrappedValue: IntegrationSettingsModel(manager))
    }

    private func entries(_ editors: Bool, other: Bool) -> [HookStatus] {
        model.rows.filter { row in
            row.isEditor == editors && ((row.detected || row.installed || row.isCustom) != other)
        }
    }

    public var body: some View {
        VStack(alignment:.leading,spacing:29) {
            IntegrationGroup(tr("Agent","Agents"),tr("管理 Island 与每个 Agent 的连接方式。","Manage how Island connects to each agent.")) {
                IntegrationRow(tr("自动配置新 Agent","Automatically configure new agents"),
                               tr("自动设置新检测到的受支持 Agent。","Set up newly detected supported agents.")) {
                    if model.running { ProgressView().controlSize(.small) }
                    Toggle(tr("自动配置","Auto-configure"),isOn:Binding(get:{ model.automatic },set:{ enabled in
                        if enabled { showAutomaticWarning = true }
                        else { model.perform { try $0.setAutomatic(false) } }
                    })).labelsHidden().toggleStyle(.switch).controlSize(.mini)
                }
                if !model.error.isEmpty || !model.notice.isEmpty {
                    Divider()
                    HStack {
                        Image(systemName:model.error.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                        Text(model.error.isEmpty ? model.notice : model.error).textSelection(.enabled)
                            .fixedSize(horizontal:false,vertical:true)
                    }.font(.system(size:11.5)).foregroundStyle(model.error.isEmpty ? Color.secondary : .orange)
                        .padding(.vertical,9)
                }
                rows(editors:false)
                Divider()
                HStack {
                    Menu {
                        ForEach(HookCatalog.all.filter { HookCatalog.forkable.contains($0.id) },id:\.id) { definition in
                            Button(definition.name + "…") { model.chooseDirectory(definition) }
                        }
                        Divider()
                        Button(revealOther ? tr("隐藏其他 Agent","Hide other agents") : tr("显示全部 Agent","Show all agents")) { revealOther.toggle() }
                        Button(revealEditors ? tr("隐藏其他 IDE","Hide other IDEs") : tr("显示全部 IDE","Show all IDEs")) { revealEditors.toggle() }
                        Button(tr("重新检测","Refresh")) { model.perform() }
                        Button(tr("查看备份","Show backups")) { reveal(model.manager.root.appendingPathComponent("backups")) }
                    } label: {
                        HStack(spacing:12) {
                            Image(systemName:"plus.circle.fill").font(.system(size:13))
                            Text(tr("添加 CLI 分支…","Add CLI profile…")).font(.system(size:13))
                        }.foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().opacity(0.65)
                    Spacer()
                }.frame(minHeight:36)
            }
            if let hostedApps { hostedApps() }
            if revealEditors || !entries(true,other:false).isEmpty {
                IntegrationGroup("IDE",tr("在 IDE 内置终端里运行 Agent 时，可通过扩展定位对应的终端标签页。","Use the extension to focus a session running in an integrated terminal.")) {
                    rows(editors:true)
                }
            }
        }
        .disabled(model.running)
        .onAppear { model.perform() }
        .alert(tr("发现其他审批工具","Another approval tool is installed"),isPresented:Binding(get:{ pendingConflict != nil },set:{ if !$0 { pendingConflict = nil } }),presenting:pendingConflict) { row in
            Button(tr("仅监控","Observe only")) { model.install(row,observeOnly:true) }
            Button(tr("取消","Cancel"),role:.cancel) {}
        } message: { row in
            Text(row.name + tr(" 已有可能等待用户输入的 Hook。仅监控会保留原来的审批流程。"," already has hooks that may wait for input. Observation keeps its existing approval flow."))
        }
        .alert(tr("自动配置检测到的 Agent？","Configure detected agents?"),isPresented:$showAutomaticWarning) {
            Button(tr("开启","Enable")) { model.perform { try $0.setAutomatic(true); try $0.configureNewAgents() } }
            Button(tr("取消","Cancel"),role:.cancel) {}
        } message: {
            Text(tr("为当前及以后检测到的工具写入配置并保留备份。跳过已有审批冲突及手动移除的接入。","Install supported integrations for current and future tools with backups. Conflicting and manually removed integrations are skipped."))
        }
        .alert(tr("移除这个配置目录？","Remove this profile?"),isPresented:Binding(get:{ pendingDeletion != nil },set:{ if !$0 { pendingDeletion = nil } }),presenting:pendingDeletion) { row in
            Button(tr("移除","Remove"),role:.destructive) { model.perform { try $0.forgetConfiguration(row.id) } }
            Button(tr("取消","Cancel"),role:.cancel) {}
        } message: { _ in Text(tr("移除 Island 写入的 Hook，并从列表中删除此配置。","Remove the Island hooks and forget this profile.")) }
        .alert(pluginAction == .restartGateway ? tr("重启 OpenClaw Gateway？","Restart OpenClaw Gateway?") : tr("更新插件设置？","Update plugin settings?"),
               isPresented:Binding(get:{ pluginRequest != nil },set:{ if !$0 { pluginRequest = nil } }),presenting:pluginRequest) { row in
            Button(tr("继续","Continue")) {
                let operation = pluginAction
                model.perform(tr("命令已完成。","Command completed.")) { try $0.performPluginAction(operation,id:row.id) }
            }
            Button(tr("取消","Cancel"),role:.cancel) {}
        } message: { row in
            Text(pluginAction == .restartGateway ? tr("重启网关会短暂中断当前连接。","Restarting interrupts current connections.") :
                 row.name + tr(" 会通过自己的命令行工具更新 Island 插件开关。"," will update the Island plugin using its own CLI."))
        }
        .sheet(item:$codexReview) { row in CodexReviewSheet(row:row,manager:model.manager) }
        .sheet(item:$details) { row in HookDetailsView(row:row,manager:model.manager) }
    }

    @ViewBuilder private func rows(editors: Bool) -> some View {
        let visible = entries(editors,other:false)
        let all = visible + ((editors ? revealEditors : revealOther) ? entries(editors,other:true) : [])
        ForEach(all) { row in
            if !editors || row.id != all.first?.id { Divider() }
            integrationRow(row)
        }
    }

    private func subtitle(_ row: HookStatus) -> String {
        if let issue = row.issues.first { return issue }
        if row.isCustom { return row.path.deletingLastPathComponent().path }
        if row.manual { return tr("通过自定义事件接入","Connect with custom events") }
        if row.installed {
            switch row.agent {
            case "codex": return tr("可在此处或 Codex 的 /hooks 中确认信任","Review here or in Codex /hooks")
            case "hermes": return row.pluginActivated ? tr("新会话生效","Applies to new sessions") : tr("需在 Hermes 中启用插件","Enable the plugin in Hermes")
            case "openclaw": return row.pluginActivated ? tr("重启 Gateway 后生效","Restart the gateway to apply") : tr("需在 OpenClaw 中启用插件","Enable the plugin in OpenClaw")
            case "trae": return tr("在全局 Hooks 设置中启用 Configured Hooks","Enable Configured Hooks in global settings")
            case "vscodeagent": return tr("重新加载窗口后生效","Reload the editor window")
            default: return row.interactive ? tr("会话与审批","Sessions and approvals") : tr("仅监控","Observation only")
            }
        }
        if row.conflict { return tr("已有交互式 Hook","Other interactive hooks detected") }
        if !row.detected { return tr("未检测到","Not detected") }
        return ""
    }

    private func integrationRow(_ row: HookStatus) -> some View {
        HStack(spacing:10) {
            IntegrationIcon(entry:row)
            VStack(alignment:.leading,spacing:2) {
                Text(row.name).font(.system(size:12.5,weight:.medium))
                let summary = subtitle(row)
                if !summary.isEmpty {
                    Text(summary).font(.system(size:11.5))
                        .foregroundStyle(row.issues.isEmpty ? Color.secondary : .orange)
                        .lineLimit(2).truncationMode(.middle).help(summary)
                }
            }
            Spacer(minLength:4)
            if row.installed && ["hermes","openclaw"].contains(row.agent) && !row.pluginActivated {
                Button(tr("启用…","Enable…")) { pluginAction = .enable; pluginRequest = row }.controlSize(.small)
            }
            if row.installed && row.agent == "codex" && row.missingEvents.isEmpty {
                Button(tr("检查授权…","Review trust…")) { codexReview = row }.controlSize(.small)
            }
            if row.installed && !row.missingEvents.isEmpty {
                Button(tr("恢复","Restore")) { model.perform { try $0.repair(row.id) } }.controlSize(.small)
            }
            Menu {
                Button(tr("查看详情…","Details…")) { details = row }
                Button(tr("在访达中显示","Reveal in Finder")) { reveal(row.path) }
                if row.installed {
                    Button(tr("修复","Repair")) { model.perform { try $0.repair(row.id) } }
                    if row.pluginActivated {
                        Button(tr("停用插件…","Disable plugin…")) { pluginAction = .disable; pluginRequest = row }
                    }
                    if row.agent == "openclaw" {
                        Button(tr("重启 Gateway…","Restart gateway…")) { pluginAction = .restartGateway; pluginRequest = row }
                    }
                    if row.canApprove {
                        if row.interactive {
                            Button(tr("改为仅监控","Switch to observation")) { model.install(row,observeOnly:true) }
                        } else if !row.conflict {
                            Button(tr("接收审批","Receive approvals")) { model.install(row) }
                        }
                    }
                } else if row.canApprove {
                    Button(tr("安装仅监控 Hook","Install observation hooks")) { model.install(row,observeOnly:true) }
                }
                if row.isCustom {
                    Divider()
                    Button(tr("移除配置目录…","Remove profile…"),role:.destructive) { pendingDeletion = row }
                }
            } label: { Image(systemName:"ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width:19).fixedSize()
                .help(tr("更多选项","More options"))
            if row.manual {
                Button(tr("接入…","Connect…")) { details = row }.controlSize(.small)
            } else {
                Toggle(row.name,isOn:Binding(get:{row.installed},set:{ enabled in
                    if !enabled { model.perform { try $0.remove(row.id) } }
                    else if row.conflict { pendingConflict = row }
                    else { model.install(row) }
                })).labelsHidden().toggleStyle(.switch).controlSize(.mini).accessibilityLabel(row.name)
            }
        }.padding(.vertical,7).frame(minHeight:subtitle(row).isEmpty ? 36 : 52)
    }

    private func reveal(_ url: URL) {
        let fm = FileManager.default
        var visible = url
        while visible.path != "/" && !fm.fileExists(atPath:visible.path) { visible.deleteLastPathComponent() }
        if visible.path != "/" { NSWorkspace.shared.activateFileViewerSelecting([visible]) }
    }
}

private struct HookDetailsView: View {
    let row: HookStatus
    let manager: HookManager
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    private var sample: String {
        "printf '%s\\n' '{\"hook_event_name\":\"SessionStart\",\"session_id\":\"example\",\"cwd\":\"/tmp\"}' | " +
            IntegrationFiles.quote(manager.helperURL.path) + " --source " + row.agent + " --observe-only"
    }
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack(spacing:9) {
                IntegrationIcon(entry:row)
                Text(row.name).font(.title3.bold())
                Spacer()
                Button(tr("完成","Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if !row.manual {
                Text(row.path.path).font(.system(size:11,design:.monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
            }
            if !row.issues.isEmpty {
                Text(row.issues.joined(separator:"\n")).font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            }
            if row.isEditor {
                Text(tr("扩展按进程、TTY 和工作目录查找唯一匹配项，只激活终端。","The extension uses the process, TTY and working directory to select a unique terminal."))
            } else {
                Text(row.events.joined(separator:" · ")).foregroundStyle(.secondary).font(.callout)
                    .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                Divider()
                Text(tr("在这个 Agent 的启动事件中调用","Run when this agent starts")).font(.headline)
                Text(sample).font(.system(size:11.5,design:.monospaced)).textSelection(.enabled)
                    .padding(11).frame(maxWidth:.infinity,alignment:.leading)
                    .background(.quaternary.opacity(0.55),in:RoundedRectangle(cornerRadius:8))
                HStack {
                    Button(copied ? tr("已复制","Copied") : tr("复制示例","Copy example")) {
                        let board = NSPasteboard.general
                        board.clearContents()
                        copied = board.setString(sample,forType:.string)
                    }
                    if row.agent == "codex" {
                        Text(tr("仅信任你核对过的 Island 命令。","Trust only Island commands you reviewed."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }.padding(22).frame(width:468)
    }
}

private struct CodexReviewSheet: View {
    let row: HookStatus
    let manager: HookManager
    @State private var snapshot: CodexHookReview?
    @State private var busy = false
    @State private var problem = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            HStack {
                Image(systemName:"checkmark.shield").font(.title2).foregroundStyle(.tint)
                Text(tr("Codex Hook 授权","Codex hook trust")).font(.title3.bold())
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            Text(tr("下列命令来自 Codex 返回的本地 Hook 清单。授权后，Codex 可在相应事件发生时执行这些命令。","Codex reported these local hooks. Trusting them allows Codex to run each command on its named event."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if let review = snapshot {
                Text(review.file.path).font(.system(size:11,design:.monospaced)).textSelection(.enabled)
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        ForEach(review.items) { entry in
                            HStack(alignment:.top,spacing:8) {
                                Image(systemName:entry.trusted ? "checkmark.circle.fill" : "circle.dashed")
                                    .foregroundStyle(entry.trusted ? Color.green : Color.secondary)
                                Text(entry.command).font(.system(size:11.5,design:.monospaced)).textSelection(.enabled)
                                    .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
                            }
                            Divider()
                        }
                    }.padding(10)
                }.frame(height:255).background(.quaternary.opacity(0.5),in:RoundedRectangle(cornerRadius:8))
                if review.pending.isEmpty {
                    Label(tr("Codex 已信任这些命令","Trusted by Codex"),systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                }
            }
            if !problem.isEmpty {
                Text(problem).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
                Text(tr("也可在 Codex 中运行 /hooks 手动确认。","You can also review them manually with /hooks in Codex."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button(tr("重新检查","Check again")) { inspect() }.disabled(busy)
                Spacer()
                Button(tr("关闭","Close")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                if let snapshot, !snapshot.pending.isEmpty {
                    Button(tr("信任以上命令","Trust these commands")) { inspect(authorizing:snapshot) }
                        .buttonStyle(.borderedProminent).disabled(busy)
                }
            }
        }.padding(22).frame(width:492).onAppear { inspect() }.interactiveDismissDisabled(busy)
    }

    private func inspect(authorizing: CodexHookReview? = nil) {
        guard !busy else { return }
        let id = row.id
        let manager = manager
        busy = true
        problem = ""
        Task {
            do {
                snapshot = try await Task.detached(priority:.userInitiated) {
                    if let authorizing { try manager.authorizeCodexHooks(authorizing) }
                    return try manager.reviewCodexHooks(id)
                }.value
            } catch {
                snapshot = nil
                problem = error.localizedDescription
            }
            busy = false
        }
    }
}
