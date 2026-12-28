import AppKit
import IslandCore
import SwiftUI

private func local(_ cn: String, _ en: String) -> String { IslandText.t(cn,en) }

struct AgentManifestFile: Identifiable, Sendable {
    var id: String { name }
    var name: String
    var bytes: Data?
    var display: String
    var events: Int
    var error: String

    static let example = """
    {
      "displayName": "My Agent",
      "fieldMap": {
        "event": "hook_event_name",
        "id": "session_id"
      },
      "eventMap": {
        "start": "SessionStart",
        "done": "Stop",
        "close": "SessionEnd"
      }
    }
    """
    static func list(_ paths: IntegrationPaths) -> [AgentManifestFile] {
        let files = (try? FileManager.default.contentsOfDirectory(at:paths.manifests,includingPropertiesForKeys:nil)) ?? []
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { file in
            let source = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "json", !source.hasPrefix("jump-"), HookManifest.validSource(source), !HookManifest.builtins.contains(source) else { return nil }
            let manifest = HookManifest(source:source,root:paths.root)
            let count = manifest.values.dict("eventMap").count
            return AgentManifestFile(name:source,bytes:try? IntegrationFiles.read(file),display:manifest.displayName,events:count,
                                     error:manifest.error == nil ? "" : local("文件无效或无法读取","Invalid or unreadable file"))
        }
    }

    static func validate(_ data: Data, name: String) throws {
        guard HookManifest.validSource(name), !HookManifest.builtins.contains(name) else { throw IntegrationError.invalid("source") }
        guard data.count <= IntegrationFiles.limit, let values = try? JSONSerialization.jsonObject(with:data) as? HookJSON else {
            throw IntegrationError.invalid("JSON")
        }
        for field in ["displayName","stdoutResponse","bundleIdentifier"] where values[field] != nil {
            guard values[field] is String else { throw IntegrationError.invalid(field) }
        }
        for field in ["eventMap","fieldMap"] where values[field] != nil {
            guard let mapping = values[field] as? [String:String], mapping.allSatisfy({
                !$0.key.hasPrefix("_") && !$0.key.isEmpty && !$0.value.hasPrefix("_") && !$0.value.isEmpty
            }) else { throw IntegrationError.invalid(field) }
        }
        if let entries = values["terminatingTools"] {
            guard let tools = entries as? [Any], tools.allSatisfy({ tool in
                if let simple = tool as? String { return !simple.isEmpty }
                if let object = tool as? HookJSON { return !object.text("name").isEmpty && (object["when"] == nil || object["when"] is HookJSON) }
                return false
            }) else { throw IntegrationError.invalid("terminatingTools") }
        }
        if let jump = values["jumpRule"] {
            guard let spec = jump as? HookJSON, spec.text("method") == "urlScheme", !spec.text("template").isEmpty,
                  !values.text("bundleIdentifier").isEmpty else { throw IntegrationError.invalid("jumpRule") }
        }
    }

    static func write(_ data: Data?, named name: String, previous: Data?, paths: IntegrationPaths) throws {
        guard HookManifest.validSource(name), !HookManifest.builtins.contains(name) else { throw IntegrationError.invalid("source") }
        if let data { try validate(data,name:name) }
        try IntegrationFiles.ownedDirectory(paths.root)
        try IntegrationFiles.ownedDirectory(paths.manifests)
        let url = paths.manifests.appendingPathComponent(name + ".json")
        if let previous, previous != data {
            let backups = paths.root.appendingPathComponent("backups")
            try IntegrationFiles.ownedDirectory(backups,requirePrivate:true)
            try IntegrationFiles.write(previous,to:backups.appendingPathComponent(name + "-" + UUID().uuidString + ".json"),replacing:nil)
        }
        if let data { try IntegrationFiles.write(data,to:url,replacing:previous) }
        else if let previous { try IntegrationFiles.delete(url,matching:previous) }
    }
}

public struct CustomAgentsSettingsView: View {
    private let paths: IntegrationPaths
    @State private var entries: [AgentManifestFile] = []
    @State private var editing: AgentManifestFile?
    @State private var deleting: AgentManifestFile?
    @State private var problem = ""
    @State private var copied = false
    @Environment(\.locale) private var locale

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, root: URL? = nil) {
        self.paths = IntegrationPaths(home:home,root:root)
    }

    public static func prompt(root: URL = IslandPaths.root) -> String {
        let paths = IntegrationPaths(root:root)
        let helper = paths.helper.path
        let directory = paths.manifests.path
        return local(
            """
            将本项目的 Agent 接入 Island。为每个会话分配稳定的 session_id，用 JSON 序列化每次事件并传给 '\(helper)' --source my-agent 的标准输入。可替换 my-agent，使用小写英文字母、数字、短横或下划线。事件包含 hook_event_name、session_id、cwd。打开时发 SessionStart，开始工作发 UserPromptSubmit 并附上 prompt，调用工具发 PreToolUse 和 PostToolUse，本轮结束发 Stop 并附上 last_assistant_message，关闭时发 SessionEnd。需要审批时发 Notification，notification_type 为 permission_prompt，在原应用中审批。可选清单在 \(directory)/my-agent.json。先用 --validate 测试样例，不记录密钥。
            """,
            """
            Connect this agent to Island. Serialize one JSON object per event and pipe it to '\(helper)' --source my-agent. Choose a unique lowercase source identifier. Keep a stable session_id, include cwd, and set hook_event_name to SessionStart, UserPromptSubmit (with prompt), PreToolUse, PostToolUse, Stop (with last_assistant_message), or SessionEnd. For a read-only approval reminder, use Notification with notification_type permission_prompt. Optionally add \(directory)/my-agent.json. Check sample inputs with --validate and omit credentials.
            """
        )
    }

    public var body: some View {
        IntegrationGroup(local("自定义 Agent","Custom Agents"),local(
            "使用标准事件无需清单。清单可以配置显示名称、事件别名、结束工具和跳转规则。",
            "Standard events need no manifest. Add one to rename an agent, map events, end a turn after a tool, or register a jump rule.")) {
            IntegrationRow(local("接入自己的 Agent","Connect your own agent"),
                           local("复制提示词交给你的编码助手。","Copy the integration instructions to your coding agent.")) {
                Button(copied ? local("已复制","Copied") : local("复制提示词","Copy prompt")) {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(Self.prompt(root:paths.root),forType:.string)
                }.controlSize(.small)
            }
            ForEach(entries) { entry in
                Divider()
                HStack(spacing:10) {
                    Text(entry.display.prefix(1)).font(.system(size:12,weight:.semibold))
                        .frame(width:22,height:22).foregroundStyle(Color.accentColor)
                        .background(Color.accentColor.opacity(0.12),in:RoundedRectangle(cornerRadius:6))
                    VStack(alignment:.leading,spacing:2) {
                        Text(entry.display).font(.system(size:13)).lineLimit(1)
                        let summary = entry.events == 0 ? entry.name : entry.name + " · \(entry.events) " + local("个事件映射","event mappings")
                        Text(entry.error.isEmpty ? summary : entry.error).font(.system(size:11.5))
                            .foregroundStyle(entry.error.isEmpty ? Color.secondary : .orange)
                    }
                    Spacer()
                    Button(local("编辑…","Edit…")) { editing = entry }.controlSize(.small).disabled(entry.bytes == nil)
                    Button { deleting = entry } label: { Image(systemName:"minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).disabled(entry.bytes == nil)
                        .help(local("删除清单","Delete manifest"))
                }.padding(.vertical,10)
            }
            Divider()
            HStack(spacing:10) {
                Button { editing = AgentManifestFile(name:"",bytes:nil,display:"",events:0,error:"") } label: {
                    Label(local("添加清单…","Add manifest…"),systemImage:"plus")
                }.buttonStyle(.borderless)
                Spacer()
                Button(local("打开文件夹","Open folder")) {
                    do {
                        try IntegrationFiles.ownedDirectory(paths.root)
                        try IntegrationFiles.ownedDirectory(paths.manifests)
                        NSWorkspace.shared.open(paths.manifests)
                    } catch { problem = error.localizedDescription }
                }.buttonStyle(.link)
                Button { reload() } label: { Image(systemName:"arrow.clockwise") }.buttonStyle(.borderless)
                    .help(local("重新载入","Reload"))
            }.font(.system(size:12)).padding(.vertical,11)
            if !problem.isEmpty {
                Text(problem).font(.caption).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true).padding(.bottom,9)
            }
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            if editing == nil { reload() }
        }
        .sheet(item:$editing,onDismiss:reload) { entry in
            ManifestEditor(paths:paths,entry:entry)
        }
        .alert(local("删除 Agent 清单？","Delete agent manifest?"),isPresented:Binding(get:{deleting != nil},set:{if !$0 { deleting = nil }}),presenting:deleting) { entry in
            Button(local("删除","Delete"),role:.destructive) {
                do { try AgentManifestFile.write(nil,named:entry.name,previous:entry.bytes,paths:paths); reload() }
                catch { problem = error.localizedDescription }
            }
            Button(local("取消","Cancel"),role:.cancel) {}
        } message: { entry in Text(entry.name + ".json · " + local("删除前会在本机保存备份。","A local backup will be kept.")) }
    }

    private func reload() {
        problem = ""
        entries = AgentManifestFile.list(paths)
    }
}

private struct ManifestEditor: View {
    let paths: IntegrationPaths
    let entry: AgentManifestFile
    @State private var name: String
    @State private var json: String
    @State private var problem = ""
    @Environment(\.dismiss) private var dismiss

    init(paths: IntegrationPaths, entry: AgentManifestFile) {
        self.paths = paths
        self.entry = entry
        _name = State(initialValue:entry.name)
        _json = State(initialValue:entry.bytes.map { String(decoding:$0,as:UTF8.self) } ?? AgentManifestFile.example)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(local("自定义 Agent","Custom agent")).font(.title3.bold())
            TextField(local("来源，例如 my-agent","Source, for example my-agent"),text:$name)
                .textFieldStyle(.roundedBorder).disabled(entry.bytes != nil)
            Text(local("以小写字母开头，支持小写字母、数字、短横和下划线。","Start with a lowercase letter. Use lowercase letters, digits, hyphens or underscores."))
                .font(.caption).foregroundStyle(.secondary)
            TextEditor(text:$json).font(.system(size:12,design:.monospaced)).scrollContentBackground(.hidden)
                .padding(10).background(.quaternary.opacity(0.5),in:RoundedRectangle(cornerRadius:8)).frame(height:260)
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange).font(.callout).textSelection(.enabled) }
            HStack {
                Button(local("检查格式","Validate")) {
                    do {
                        try AgentManifestFile.validate(Data(json.utf8),name:name)
                        if let object = try? JSONSerialization.jsonObject(with:Data(json.utf8)) {
                            json = IntegrationFiles.text(object,pretty:true)
                        }
                        problem = ""
                    } catch { problem = error.localizedDescription }
                }
                Spacer()
                Button(local("取消","Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(local("保存","Save")) {
                    do {
                        try AgentManifestFile.write(Data(json.utf8),named:name,previous:entry.bytes,paths:paths)
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }.frame(width:440).padding(22)
    }
}
