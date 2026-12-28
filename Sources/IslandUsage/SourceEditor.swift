import SwiftUI
import AppKit
import IslandCore

struct SourceEditor: View {
    @ObservedObject var center: UsageCenter
    @State var draft: UsageSource
    var allowType: Bool
    var bind: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var dshDirectory: URL?
    @State private var imported = false
    @State private var accountLabel = ""
    @State private var intervalText = ""
    @State private var error = ""
    @State private var copied = false
    @State private var saved = false

    private let icons = ["terminal", "server.rack", "creditcard", "wallet.bifold", "banknote", "waveform", "building.2", "cpu", "bolt"]
    private let guide = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("Docs/Usage.md")

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(allowType ? uText("添加来源", "Add source") : uText("编辑来源", "Edit source")).font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    UsageGroup("") {
                        if allowType {
                            UsageRow(uText("类型", "Type")) {
                                Picker("", selection: $draft.kind) {
                                    ForEach(UsageSourceType.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
                                }.labelsHidden().frame(width: 232)
                            }
                            Divider()
                        }
                        UsageRow(uText("显示名称", "Display name")) {
                            TextField(uText("例如 工作室", "Studio"), text: $draft.name).frame(width: 205)
                        }
                        Divider()
                        UsageRow(uText("图标", "Icon")) {
                            HStack(spacing: 7) {
                                ForEach(icons, id: \.self) { icon in
                                    Button { draft.symbol = icon } label: {
                                        Image(systemName: icon).font(.system(size: 13)).frame(width: 23, height: 23)
                                            .foregroundStyle(draft.symbol == icon ? Color.accentColor : .secondary)
                                            .background(draft.symbol == icon ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                    }.buttonStyle(.plain).accessibilityLabel(icon)
                                }
                            }
                        }
                    }
                    if draft.kind != .script {
                        UsageGroup(draft.kind.title, connectionNote) {
                            if draft.kind == .relay {
                                field(uText("基础网址", "Base URL"), "https://api.example.com", $draft.server)
                                Divider()
                                field(uText("用户 ID", "User ID"), "123", $draft.userID)
                                Divider()
                            } else if draft.kind == .devin {
                                field(uText("组织 ID", "Organization ID"), "org-…", $draft.userID)
                                Divider()
                            } else if draft.kind == .cursorTeam {
                                field(uText("成员邮箱", "Member email"), "member@example.com", $draft.userID)
                                Divider()
                            } else if draft.kind == .xai {
                                field(uText("团队 ID", "Team ID"), "xxxxxxxx-xxxx-…", $draft.userID)
                                Divider()
                            } else if draft.kind == .kimiWeb {
                                field(uText("本机地址", "Local origin"), "http://127.0.0.1:58627", $draft.server)
                                Divider()
                            }
                            if draft.kind.requiresSecret {
                                UsageRow(draft.kind.credentialTitle) {
                                    if draft.kind == .deepseek && imported {
                                        Label(uText("已从 DSH 载入密钥", "Key loaded from DSH"), systemImage: "key.fill")
                                            .font(.callout).foregroundStyle(.secondary)
                                    } else {
                                        SecureField(allowType ? uText("必填", "Required") : uText("留空保留已存令牌", "Blank keeps the saved token"), text: $token)
                                            .frame(width: 222).disabled(dshDirectory != nil)
                                    }
                                }
                                Divider()
                                if draft.kind == .deepseek && allowType {
                                    UsageRow("DSH", dshHelp) {
                                        if dshDirectory != nil {
                                            ProgressView().controlSize(.small)
                                        } else if imported {
                                            Button(uText("改为手动输入", "Enter manually")) {
                                                token = ""
                                                imported = false
                                                error = ""
                                            }
                                        } else {
                                            Button(uText("选择 DSH 目录…", "Choose DSH folder…")) { chooseDSHDirectory() }
                                                .disabled(center.isPreview)
                                        }
                                    }
                                    Divider()
                                }
                                if draft.kind == .deepseek {
                                    field(uText("账号备注", "Account label"), uText("例如 工作室", "Studio"), $accountLabel)
                                    Divider()
                                }
                            } else if draft.kind == .antigravityCLI {
                                UsageRow(uText("只读命令", "Read-only command")) {
                                    Text(verbatim:"agy usage --json").font(.system(size: 12,design:.monospaced)).textSelection(.enabled)
                                }
                                Divider()
                            }
                            field(uText("刷新间隔（分钟）", "Refresh interval (min)"), uText("留空自动，0 仅手动", "Blank for auto, 0 for manual"), $intervalText)
                        }
                    } else {
                        UsageGroup(draft.kind.title, uText("保存后，从标准输入传入完整 JSON。添加 --validate 可只校验，不推送。",
                                                         "Send one complete JSON reading on stdin. Add --validate to check without delivery.")) {
                            VStack(alignment: .leading, spacing: 9) {
                                Text(Self.command(for: draft.id, root: center.root))
                                    .textSelection(.enabled).font(.system(size: 11, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                                Button(copied ? uText("已复制", "Copied") : uText("复制推送命令", "Copy push command")) {
                                    copyUsageText(Self.command(for: draft.id, root: center.root))
                                    copied = true
                                }
                            }.controlSize(.small).padding(.vertical, 11)
                        }
                    }
                    UsageGroup(uText("显示", "Display")) {
                        UsageRow(uText("余额和额度", "Balances and limits")) {
                            Picker("", selection: $draft.display) {
                                ForEach(UsageSource.Display.allCases, id: \.self) { style in Text(style.title).tag(style) }
                            }.labelsHidden().fixedSize()
                        }
                    }
                    if let link = draft.kind.documentation {
                        HStack(alignment:.firstTextBaseline,spacing:12) {
                            Text(draft.kind.requiresSecret ?
                                uText("密钥仅存入本应用钥匙串。连接后按设置的间隔查询。","Keys stay in this app’s Keychain. Connected sources refresh on the chosen schedule.") :
                                uText("仅在你添加来源后运行此命令。","The command runs only after you add this source."))
                                .font(.system(size:11.5)).foregroundStyle(.secondary)
                                .fixedSize(horizontal:false,vertical:true)
                            Spacer(minLength:0)
                            Link(uText("官方文档","Provider docs"),destination:link).font(.callout)
                        }
                    }
                    if draft.kind == .script || draft.kind == .relay {
                        HStack {
                            Link(uText("查看兼容格式", "Format guide"), destination: guide)
                            Spacer()
                            Button(uText("复制提示词", "Copy prompt")) {
                                let command = Self.command(for: draft.id, root: center.root)
                                copyUsageText(uText("为我的服务写一个用量适配脚本，格式参考 \(guide.absoluteString)。命令用 \(command)，先加 --validate 用模拟数据校验。不要读取或发送真实凭据。",
                                                    "Write a usage adapter for my provider using \(guide.absoluteString). Use \(command) with --validate and synthetic data first. Do not read or send credentials."))
                            }
                        }.controlSize(.small)
                    }
                }.padding(2)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).font(.caption) }
            HStack {
                Spacer()
                Button(uText("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saveLabel) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || center.isPreview || saved ||
                              dshDirectory != nil || (draft.kind == .deepseek && allowType && token.isEmpty))
            }
        }
        .padding(21).frame(width: 480, height: 568)
        .onAppear {
            intervalText = draft.refreshMinutes.map { String($0) } ?? (draft.kind == .antigravityCLI || draft.kind == .kimiWeb ? "0" : "")
            if draft.kind == .deepseek && !allowType && !concealedLabel {
                accountLabel = center.preferences.accountNames[UsageReading.id(draft.id, "")] ?? ""
            }
        }
        .task(id: dshDirectory) {
            guard let directory = dshDirectory, draft.kind == .deepseek, allowType, !center.isPreview else { return }
            let result = await Task.detached(priority: .userInitiated) {
                let scoped = directory.startAccessingSecurityScopedResource()
                defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
                return Result { try DeepSeekImport.key(in: directory) }
            }.value
            guard !Task.isCancelled, draft.kind == .deepseek, dshDirectory == directory else { return }
            dshDirectory = nil
            switch result {
            case .success(let value):
                token = value
                imported = true
                error = ""
                if intervalText.isEmpty { intervalText = "0" }
            case .failure(let problem):
                error = (problem as? DeepSeekImport.Failure ?? .unsafe).message
            }
        }
        .onDisappear {
            dshDirectory = nil
            token = ""
            imported = false
        }
        .onChange(of: draft.kind) { previous, value in
            if draft.name.isEmpty || draft.name == previous.title {
                draft.name = value.isAdditional || value == .deepseek ? value.title : ""
            }
            if value == .antigravityCLI || value == .kimiWeb { intervalText = "0" }
            else if previous == .antigravityCLI || previous == .kimiWeb { intervalText = "" }
            draft.symbol = value.symbol
            draft.server = ""
            draft.userID = ""
            token = ""
            imported = false
            dshDirectory = nil
            accountLabel = ""
            error = ""
            copied = false
        }
    }

    private var concealedLabel: Bool {
        center.preferences.hideAccountEmails &&
            center.preferences.accountNames[UsageReading.id(draft.id, "")]?.contains("@") == true
    }

    private var dshHelp: String {
        uText("仅读取所选目录中 .credentials.yaml 或 .env 的 DEEPSEEK_API_KEY。保存后不再访问该目录。",
              "Read only DEEPSEEK_API_KEY from .credentials.yaml or .env in the selected folder. Island won’t revisit it after saving.")
    }

    private func chooseDSHDirectory() {
        guard !center.isPreview, draft.kind == .deepseek, allowType else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.resolvesAliases = false
        panel.message = dshHelp
        panel.prompt = uText("导入密钥", "Import key")
        panel.begin { response in
            guard response == .OK, draft.kind == .deepseek, !saved else { return }
            dshDirectory = panel.url
        }
    }

    private var saveLabel: String {
        if draft.enabled && (draft.kind.isAdditional || draft.kind == .deepseek) && center.preferences.enabled {
            return allowType ? uText("添加并查询","Connect and check") : uText("保存并查询","Save and check")
        }
        return allowType ? uText("添加","Add") : uText("保存","Save")
    }

    static func command(for id: String, root: URL) -> String {
        let defaultPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".island")
        let env = root.standardizedFileURL.path == defaultPath.path ? "" : "ISLAND_HOME=" + ClaudeUsageBridge.quote(root.path) + " "
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/island")
        let tool = FileManager.default.isExecutableFile(atPath: helper.path) ? ClaudeUsageBridge.quote(helper.path) : "island"
        return env + tool + " usage push --source " + id
    }

    private var connectionNote: String {
        switch draft.kind {
        case .relay: return uText("使用 HTTPS。本机 localhost 和 127.0.0.1 可使用 HTTP。令牌存入钥匙串，地址或用户 ID 改变时需重新输入。每美元按 500,000 单位换算。",
                                  "Use HTTPS or local HTTP on localhost or 127.0.0.1. Changing the URL or user ID requires a new Keychain token. Conversion uses 500,000 units per USD.")
        case .deepseek: return uText("使用 DeepSeek 官方 API 密钥查询各币种余额，密钥存入钥匙串。", "Read balances from the official DeepSeek API. The key is stored in Keychain.")
        case .devin: return uText("需要企业组织服务用户令牌及独立 ACU 预算。通过 v3 接口只读查询当前计费周期。", "Requires an Enterprise service token and individual ACU budget. Uses read-only v3 queries for the current cycle.")
        default: return draft.kind.providerNote
        }
    }

    private func field(_ title: String, _ placeholder: String, _ value: Binding<String>) -> some View {
        UsageRow(title) { TextField(placeholder, text: value).frame(width: 222) }
    }
    private func save() {
        let interval = intervalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard interval.isEmpty || (0...1440).contains(Int(interval) ?? -1) else {
            error = uText("刷新间隔需为 0 到 1440 的整数。", "Choose an interval from 0 to 1440 minutes.")
            return
        }
        draft.refreshMinutes = Int(interval)
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.server = draft.server.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.userID = draft.userID.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let keepLabel = concealedLabel && accountLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            try center.saveSource(draft, token: token, accountLabel: draft.kind == .deepseek && !keepLabel ? accountLabel : nil)
            if let bind {
                center.preferences.bindings[bind] = draft.id
                if bind == "agy" { center.preferences.bindings["antigravity"] = draft.id }
                if bind == "kimi" { center.preferences.bindings["kimicode"] = draft.id }
            }
            saved = true
            dismiss()
        } catch let e as DeepSeekImport.Failure {
            error = e.message
        } catch let e as UsageFailure {
            error = e.description
        } catch { self.error = uText("无法保存来源。", "Could not save the source.") }
    }
}

struct SourceDetails: View {
    @ObservedObject var center: UsageCenter
    let choice: SourceChoice
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var confirming = false
    @State private var copied = false
    @State private var error = ""
    @State private var credit: UsageReading?
    @State private var redeem = false

    private var custom: UsageSource? { center.preferences.sources.first { $0.id == choice.id } }
    private var readings: [UsageReading] { center.readings.filter { $0.provider == choice.id } }
    private var suggested: UsageSource {
        let kind: UsageSourceType
        switch choice.id {
        case "agy", "antigravity": kind = .antigravityCLI
        case "cursor": kind = .cursorTeam
        case "kimi","kimicode": kind = .kimiWeb
        case "glm","zcode": kind = .glm
        case "minimax": kind = .miniMax
        default: kind = .script
        }
        return UsageSource(kind:kind,name:kind.isAdditional ? kind.title : choice.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                ProviderIcon(id: choice.id, symbol: custom?.symbol, side: 25)
                Text(custom?.name ?? choice.name).font(.title2.bold())
                Spacer()
                if center.networkBusy.contains(choice.id) { ProgressView().controlSize(.mini) }
                Button {
                    if let source = custom { center.refreshSource(source) }
                    else { center.refresh(includingAntigravity: choice.id == "agy") }
                } label: { Image(systemName: "arrow.clockwise") }
                .disabled(custom?.kind == .script || !center.preferences.tracks(choice.id))
                .help(uText("刷新用量", "Refresh usage"))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let text = readings.lazy.compactMap({ center.lastKnownHint(for: $0) }).first ??
                        center.lastError[choice.id]?.description ?? (choice.id == "codex" ? center.codexRefreshError : nil) {
                        Label(text, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                    if readings.isEmpty {
                        noReading
                    } else {
                        ForEach(readings) { item in
                            ReadingDetails(center: center, item: item, credit: $credit, redeem: $redeem)
                        }
                    }
                    if let source = custom {
                        if source.kind == .script {
                            UsageGroup(uText("脚本推送", "Script push")) {
                                UsageRow(uText("上次推送", "Last push"), center.latest(choice.id)?.updatedAt.formatted() ?? "—") {
                                    Button(copied ? uText("已复制", "Copied") : uText("复制推送命令", "Copy push command")) {
                                        copyUsageText(SourceEditor.command(for: source.id, root: center.root))
                                        copied = true
                                    }
                                }
                            }
                        }
                        HStack {
                            Button(uText("编辑…", "Edit…")) { editing = true }
                            Spacer()
                            Button(uText("移除来源", "Remove source"), role: .destructive) { confirming = true }
                        }
                    }
                }.padding(2)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).font(.caption) }
            HStack {
                Spacer()
                Button(uText("完成", "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(21).frame(width: 450, height: 476)
        .sheet(isPresented: $editing) {
            SourceEditor(center: center, draft: custom ?? suggested, allowType: custom == nil,
                         bind: custom == nil ? choice.id : nil)
        }
        .popover(item: $credit) { item in ResetCardView(reading: item, center: center) }
        .alert(uText("移除此来源？", "Remove source?"), isPresented: $confirming) {
            Button(uText("取消", "Cancel"), role: .cancel) {}
            Button(uText("移除", "Remove"), role: .destructive) {
                do { if let source = custom { try center.deleteSource(source) }; dismiss() }
                catch { self.error = uText("无法移除来源。", "Could not remove the source.") }
            }
        } message: { Text(uText("解除 Agent 绑定，保留本地用量历史。", "Remove bindings and keep local usage history.")) }
        .alert(uText("使用一张重置卡？", "Use one reset credit?"), isPresented: $redeem) {
            Button(uText("取消", "Cancel"), role: .cancel) {}
            Button(uText("使用", "Redeem"), role: .destructive) { center.redeemCodex(automatically: false) }
        } message: {
            Text(uText("将为当前 Codex CLI 账号实际使用一张重置卡，无法撤销。", "This consumes one reset credit for the current Codex CLI account and cannot be undone."))
        }
    }

    private var noReading: some View {
        UsageGroup(uText("没有可用读数", "No reading available")) {
            VStack(alignment: .leading, spacing: 11) {
                if !center.preferences.tracks(choice.id) {
                    Text(uText("来源已关闭。", "Tracking is disabled."))
                } else if let source = custom {
                    Text(source.kind == .script ? uText("复制命令并从自己的脚本上报读数。", "Copy the command and submit a reading from your script.") :
                         uText("请检查连接或稍后刷新。", "Check the connection or refresh later."))
                } else if choice.id == "claude" {
                    Text(uText("连接 Claude Code 状态栏后，下一次回复会带来最新额度。", "Connect the Claude Code status line. Quotas update with the next reply."))
                } else if choice.id == "codex" {
                    Text(uText("在 Codex 中运行一次任务，或在用量设置中启用 Codex CLI 刷新。", "Run a Codex task or enable Codex CLI refresh in Usage settings."))
                } else {
                    Text(suggested.kind.isAdditional ? suggested.kind.providerNote :
                         uText("此服务可绑定脚本推送或中转站。Island 不会读取服务商的登录凭据。", "Connect a script or relay for this provider. Island does not access its login credentials."))
                    Button(uText("连接来源…", "Connect source…")) { editing = true }
                }
            }.foregroundStyle(.secondary).padding(.vertical, 13)
        }
    }
}

private struct ReadingDetails: View {
    @ObservedObject var center: UsageCenter
    let item: UsageReading
    @Binding var credit: UsageReading?
    @Binding var redeem: Bool
    @State private var name = ""

    var body: some View {
        UsageGroup([center.accountTitle(item), item.plan].filter { !$0.isEmpty }.joined(separator: " · ")) {
            UsageRow(uText("账号备注", "Account label")) {
                TextField(center.accountTitle(item).nonempty ?? item.name, text: $name).frame(width: 165)
                Button(uText("保存", "Save")) { center.preferences.accountNames[item.id] = name.nonempty }
                    .disabled(maskedAlias && name.isEmpty)
            }
            Divider()
            ForEach(item.windows.indices, id: \.self) { i in UsageWindowMeter(window: item.windows[i], remaining: center.preferences.remaining).padding(.vertical, 8) }
            ForEach(item.balances.indices, id: \.self) { i in
                let wallet = item.balances[i]
                UsageRow(uText("余额", "Balance")) {
                    Text(center.preferences.displayBalance(wallet, provider: item.provider)).monospacedDigit()
                    if let limit = wallet.limit {
                        Text("/ " + center.preferences.displayBalance(wallet, provider: item.provider, value: limit)).foregroundStyle(.secondary)
                    }
                }
                if center.preferences.warnEnabled, center.preferences.sources.contains(where: { $0.id == item.provider }) {
                    WalletThreshold(center: center, provider: item.provider, wallet: wallet, index: i)
                }
            }
            if let cards = item.resetCards, cards.count > 0 {
                Divider()
                UsageRow(uText("重置卡", "Reset credits"), cards.earliestExpiry.map { UsageFormat.time($0) } ?? "") {
                    Button("RESET × \(cards.count)") { credit = item }
                    if item.provider == "codex", center.preferences.localCodexRefresh,
                       center.codexSnapshot?.reading.id == item.id, center.codexSnapshot?.firstCreditID != nil {
                        Button(uText("使用…", "Use…")) { redeem = true }
                            .disabled(center.networkBusy.contains("codex") || center.isPreview)
                    }
                }
            }
            Divider()
            UsageRow(uText("更新于", "Updated"), item.updatedAt.formatted()) {
                Button(uText("在顶部显示", "Pin in header")) { center.preferences.preferredProvider = item.id }
            }
        }
        .onChange(of: maskedAlias, initial: true) { _, masked in
            name = masked ? "" : center.preferences.accountNames[item.id] ?? ""
        }
    }

    private var maskedAlias: Bool {
        center.preferences.hideAccountEmails && center.preferences.accountNames[item.id]?.contains("@") == true
    }
}

private struct WalletThreshold: View {
    @ObservedObject var center: UsageCenter
    let provider: String
    let wallet: UsageAmount
    let index: Int
    @State private var value = ""
    @State private var invalid = false
    private var key: String { UsageSource.walletKey(index: index, amount: wallet) }
    var body: some View {
        UsageRow(uText("\(wallet.unit) 余额低于", "Warn below \(wallet.unit)"), invalid ? uText("请输入有效金额", "Enter a valid amount") : uText("留空关闭，余额用尽时仍会提醒。", "Leave blank to disable. Zero still alerts.")) {
            TextField(uText("关闭", "Off"), text: $value).frame(width: 88)
            Button(uText("保存", "Save")) {
                guard let i = center.preferences.sources.firstIndex(where: { $0.id == provider }) else { return }
                let amount = ProviderDecoder.decimal(value)
                invalid = !value.isEmpty && (amount == nil || (amount ?? 0) < 0)
                if !invalid { center.preferences.sources[i].walletThresholds[key] = amount }
            }
        }.onAppear {
            value = center.preferences.sources.first(where: { $0.id == provider })?.walletThresholds[key].map { "\($0)" } ?? ""
        }
    }
}
