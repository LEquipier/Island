import SwiftUI
import AppKit
import IslandCore

struct SourceChoice: Identifiable {
    let id: String
    let name: String
    let custom: UsageSource?
    init(_ id: String, _ title: String? = nil, source: UsageSource? = nil) {
        self.id = id
        self.name = title ?? UsageFormat.provider(id)
        self.custom = source
    }
}

public struct UsageSettingsView: View {
    @ObservedObject var center: UsageCenter
    @State private var selected: SourceChoice?
    @State private var adding: UsageSource?
    @State private var setupBridge = false
    @State private var bridgeStatus: ClaudeUsageBridge.Status?
    @State private var bridgeError = false
    @State private var threshold = 95
    @State private var expiry = 24
    @State private var showAutoConfirm = false
    @State private var showBindings = false
    @State private var showActivity = false

    public init(center: UsageCenter) { self.center = center }

    private var options: [SourceChoice] {
        var list: [SourceChoice] = [
            .init("claude", "Claude"), .init("codex", "Codex")
        ]
        let fm = FileManager.default
        let configured = Set(center.preferences.sources.map(\.kind))
        if !configured.contains(.antigravityCLI) && (center.isPreview || fm.fileExists(atPath: "/Applications/Antigravity.app") ||
            fm.fileExists(atPath: center.home.appendingPathComponent(".gemini/antigravity-cli").path)) {
            list.append(.init("agy", "Antigravity"))
        }
        if !configured.contains(.cursorTeam) && (center.isPreview || fm.fileExists(atPath: "/Applications/Cursor.app") ||
            fm.fileExists(atPath: center.home.appendingPathComponent(".cursor").path)) {
            list.append(.init("cursor", "Cursor"))
        }
        if !configured.contains(.kimiWeb) && fm.fileExists(atPath:center.home.appendingPathComponent(".kimi-code").path) {
            list.append(.init("kimi","Kimi Code"))
        }
        for reading in center.readings where !reading.provider.hasPrefix("custom.") && !list.contains(where: { $0.id == reading.provider }) {
            list.append(.init(reading.provider, reading.name))
        }
        list += center.preferences.sources.map { SourceChoice($0.id, center.sourceTitle($0), source: $0) }
        return list
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 29) {
            UsageGroup("") {
                UsageToggle(uText("显示用量限额", "Show usage limits"), $center.preferences.enabled,
                            uText("从本机 Agent 日志读取额度与消耗。授权服务商连接后，只向对应服务商查询限额，不会向 Island 上传内容。", "Read usage from local agent logs. Connected providers are queried directly for limits."))
            }
            if center.preferences.enabled {
                sources
                accountConnections
                display
                alerts
                resetCards
                codexConnection
                autoReset
                localActivity
                bindings
            }
        }
        .onAppear { bridgeStatus = bridge.status }
        .sheet(item: $selected) { choice in
            SourceDetails(center: center, choice: choice)
        }
        .sheet(item: $adding) { draft in SourceEditor(center: center, draft: draft, allowType: true) }
        .alert(uText("连接 Claude 状态栏？", "Connect Claude’s status line?"), isPresented: $setupBridge) {
            Button(uText("取消", "Cancel"), role: .cancel) {}
            Button(uText("连接", "Connect")) { updateBridge(remove: false) }
        } message: {
            Text(uText("Island 会在 Claude 的 settings.json 中加入用量桥接，保留原有状态栏输出。你可以随时在此移除。",
                       "Island adds a usage bridge to Claude’s settings.json and preserves existing status output. Remove it here at any time."))
        }
        .alert(uText("开启自动使用重置卡？", "Automatically redeem reset credits?"), isPresented: $showAutoConfirm) {
            Button(uText("取消", "Cancel"), role: .cancel) {}
            Button(uText("开启", "Enable")) {
                if let current = center.codexSnapshot, !current.fingerprint.isEmpty {
                    center.preferences.codexResetAuthorizedID = current.fingerprint
                    center.preferences.codexResetAutoUse = true
                }
            }
        } message: {
            let name = center.codexSnapshot.map { center.accountTitle($0.reading) } ?? "CLI"
            Text(uText("仅为 \(name) 开启。达到任一条件时将实际使用一张 Codex 重置卡，操作无法撤销。切换账号后不会自动使用。",
                       "This applies only to \(name). Meeting either condition will spend a real Codex reset credit. Redemption is irreversible and stops if accounts change."))
        }
    }

    private var sources: some View {
        UsageGroup(uText("来源", "Sources")) {
            ForEach(options) { item in
                HStack(spacing: 9) {
                    Button { selected = item } label: {
                        HStack(spacing: 10) {
                            SourceIcon(item: item)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                Text(detail(item)).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if center.networkBusy.contains(item.id) { ProgressView().controlSize(.mini) }
                    if let count = center.readings.filter({ $0.provider == item.id }).compactMap(\.resetCards?.count).max(), count > 0 {
                        Text("RESET ×\(count)").font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
                    }
                    Toggle(item.name, isOn: enable(item)).toggleStyle(.switch).labelsHidden().controlSize(.mini).accessibilityLabel(item.name)
                    Button { selected = item } label: {
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    }.buttonStyle(.plain).accessibilityLabel(item.name)
                }
                .frame(minHeight: 52)
                Divider()
            }
            Button { adding = UsageSource(name: "") } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus.circle.fill").foregroundStyle(.secondary)
                    Text(uText("添加来源…", "Add source…")).font(.system(size: 13))
                    Spacer()
                }
                .frame(height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private func detail(_ item: SourceChoice) -> String {
        if !center.preferences.tracks(item.id) { return uText("已关闭", "Off") }
        if let error = center.lastError[item.id] { return error.description }
        let values = center.readings.filter { $0.provider == item.id }
        guard let first = values.first else {
            if item.custom == nil && ["agy","cursor","kimi"].contains(item.id) {
                return uText("选择连接方式后查询","Select a connection to start tracking")
            }
            return uText("没有可用读数", "No reading available")
        }
        let updated = first.updatedAt.formatted(date: Calendar.current.isDateInToday(first.updatedAt) ? .omitted : .numeric, time: .shortened)
        return uText("账号 \(values.count) · 更新于 \(updated)", "\(values.count) accounts · Updated \(updated)")
    }

    private func enable(_ item: SourceChoice) -> Binding<Bool> {
        Binding(get: { center.preferences.tracks(item.id) }, set: { enabled in
            if let index = center.preferences.sources.firstIndex(where: { $0.id == item.id }) {
                center.preferences.sources[index].enabled = enabled
                if enabled { center.refreshSource(center.preferences.sources[index]) }
            } else if enabled { center.preferences.disabledProviders.remove(item.id) }
            else { center.preferences.disabledProviders.insert(item.id) }
        })
    }

    private var bridge: ClaudeUsageBridge { ClaudeUsageBridge(home: center.home, root: center.root) }

    private func updateBridge(remove: Bool) {
        guard !center.isPreview else { return }
        do {
            if remove { try bridge.remove() } else { try bridge.install() }
            bridgeError = false
        } catch { bridgeError = true }
        bridgeStatus = bridge.status
    }

    private var accountConnections: some View {
        UsageGroup(uText("本地登录授权", "Local connections")) {
            UsageRow(uText("连接 Claude Code 状态栏", "Connect Claude Code status line"), bridgeCaption) {
                if bridgeStatus == .connected {
                    Button(uText("移除桥接", "Remove bridge")) { updateBridge(remove: true) }.disabled(center.isPreview)
                } else {
                    Button(uText("连接用量", "Connect")) { setupBridge = true }
                        .disabled(bridgeStatus != .ready || center.isPreview || !center.preferences.tracks("claude"))
                }
            }
        }
    }

    private var codexConnection: some View {
        UsageGroup("Codex CLI") {
            UsageToggle(uText("通过 Codex CLI 刷新用量", "Refresh through Codex CLI"), $center.preferences.localCodexRefresh,
                        uText("使用 Codex app-server 查询当前账号与重置卡。关闭时仍可从本地日志读取额度。", "Use Codex app-server to query the current account and reset credits. Local logs work without it."))
                .disabled(!center.preferences.tracks("codex") || center.isPreview)
            if center.preferences.localCodexRefresh && !center.codexStatus.isEmpty {
                Text(center.codexStatus).font(.caption).foregroundStyle(.secondary).padding(.bottom, 9)
            }
        }
    }

    private var bridgeCaption: String {
        if bridgeError { return uText("未能修改状态栏。请检查配置文件和写入权限。", "Check Claude’s configuration and write permissions.") }
        switch bridgeStatus {
        case .connected: return uText("已连接。移除后原有状态栏保持不变。", "Connected. Removing the bridge keeps your original status line.")
        case .changed: return uText("状态栏已被手动修改，保留你的配置。", "The status line changed outside Island and has been left untouched.")
        case .helperMissing: return uText("请从完整的 Island.app 打开。", "Open the packaged Island.app to connect.")
        case .unsupported: return uText("请检查现有状态栏和 settings.json 格式。", "Check the status line and settings.json format.")
        default: return uText("从 Claude 自己的状态栏输入中读取订阅额度，保留现有输出。", "Read limits from Claude’s own status input while keeping the output unchanged.")
        }
    }

    private var display: some View {
        UsageGroup(uText("显示", "Display")) {
            UsageRow(uText("显示数值", "Show")) {
                Picker("", selection: $center.preferences.remaining) {
                    Text(uText("已用量", "Used")).tag(false)
                    Text(uText("剩余量", "Remaining")).tag(true)
                }.labelsHidden().fixedSize().accessibilityLabel(uText("显示数值", "Show"))
            }
            Divider()
            UsageToggle(uText("隐藏用量账号邮箱", "Hide account email addresses"), $center.preferences.hideAccountEmails,
                        uText("用编号代替邮箱，已设置的非邮箱备注仍会显示。", "Replace email addresses with account numbers and keep other labels visible."))
            Divider()
            UsageRow(uText("Codex 额外积分", "Codex extra credits"),
                     uText("按 25 积分约合 1 美元估算，仅用于显示。", "The estimate uses 25 credits per US dollar for display only.")) {
                Picker("", selection: $center.preferences.codexCreditDisplay) {
                    Text(uText("积分", "Credits")).tag(CodexCreditDisplay.credits)
                    Text(uText("约合美元", "Estimated USD")).tag(CodexCreditDisplay.estimatedUSD)
                }.labelsHidden().fixedSize().accessibilityLabel(uText("Codex 额外积分", "Codex extra credits"))
            }
            Divider()
            UsageRow(uText("首选服务商", "Preferred provider")) {
                Picker("", selection: $center.preferences.preferredProvider) {
                    Text(uText("自动（跟随会话）", "Automatic (follow session)")).tag("auto")
                    ForEach(options) { item in Text(item.name).tag(item.id) }
                    ForEach(center.readings.filter { !$0.account.isEmpty }) { reading in
                        Text(reading.name + " · " + center.accountTitle(reading)).tag(reading.id)
                    }
                }.labelsHidden().frame(maxWidth: 215).accessibilityLabel(uText("首选服务商", "Preferred provider"))
            }
            Divider()
            UsageRow(uText("岛和菜单栏上的用量", "Usage on the island and menu bar"),
                     uText("岛 " + (center.preferences.showCollapsed ? "已开" : "已关") + " · 菜单栏 " + (center.preferences.showMenuBar ? "已开" : "已关"),
                           "Island " + (center.preferences.showCollapsed ? "on" : "off") + " · Menu bar " + (center.preferences.showMenuBar ? "on" : "off"))) {
                if let open = center.onDisplaySettings {
                    Button(uText("在显示中设置", "Open Display"), action: open)
                }
            }
        }
    }

    private var alerts: some View {
        UsageGroup(uText("提醒", "Alerts")) {
            UsageToggle(uText("用量预警", "Usage warnings"), $center.preferences.warnEnabled,
                        uText("用到预警线或用完时，在灵动岛中提醒。", "Alert when crossing a warning line or reaching the limit."))
            if center.preferences.warnEnabled {
                Divider()
                UsageRow(uText("窗口", "Windows")) {
                    HStack(spacing: 13) {
                        Toggle(uText("5 小时", "5 hours"), isOn: $center.preferences.warnShort)
                        Toggle(uText("7 天及更长", "7 days or more"), isOn: $center.preferences.warnLong)
                    }.toggleStyle(.checkbox)
                }
                Divider()
                ForEach(center.preferences.warningThresholds.sorted() + [100], id: \.self) { value in
                    thresholdRow(value)
                    Divider()
                }
                UsageRow(uText("添加预警线…", "Add a threshold…"), uText("用完时总会提醒。", "Exhaustion always triggers an alert.")) {
                    Stepper("\(threshold)%", value: $threshold, in: 1...99).fixedSize()
                    Button(uText("添加", "Add")) {
                        center.preferences.warningThresholds.append(threshold)
                        center.preferences.warningThresholds.sort()
                    }.disabled(center.preferences.warningThresholds.contains(threshold))
                }
            }
            Divider()
            UsageToggle(uText("额度恢复提醒", "Recovery alerts"), $center.preferences.resetReminder,
                        uText("额度回满或提前重置时提醒。", "Alert on recovery or an early reset."))
        }
    }

    private func thresholdRow(_ value: Int) -> some View {
        let muted = center.preferences.mutedThresholds.contains(value)
        return HStack(spacing: 11) {
            Text(value == 100 ? uText("用完", "Exhausted") : uText("预警线", "Threshold"))
                .font(.system(size: 12))
            Spacer()
            Text("\(value)%").monospacedDigit().fontWeight(.medium).foregroundStyle(Color.quota(Double(value)))
            Button {
                if muted { center.preferences.mutedThresholds.remove(value) } else { center.preferences.mutedThresholds.insert(value) }
            } label: { Image(systemName: muted ? "speaker.slash" : "speaker.wave.2").frame(width: 18) }
            .help(muted ? uText("取消静音", "Unmute") : uText("静音提示音", "Mute"))
            Button(uText("预览", "Preview")) {
                let item = center.preferredReading
                center.onAlert?(.init(title: (item?.name ?? "Island") + uText(" 用量预警", " usage warning"),
                                      message: "5h · \(value)%", provider: item?.provider ?? "codex",
                                      kind: value == 100 ? .exhausted : .warning, percent: Double(value), windowLabel: "5h"))
            }.foregroundStyle(Color.accentColor)
            Button {
                center.preferences.warningThresholds.removeAll { $0 == value }
                center.preferences.mutedThresholds.remove(value)
            } label: { Image(systemName: "minus.circle").opacity(value == 100 ? 0 : 1) }
            .disabled(value == 100).help(uText("删除预警线", "Remove threshold"))
        }
        .buttonStyle(.plain).font(.system(size: 12)).padding(.vertical, 9)
    }

    private var resetCards: some View {
        UsageGroup(uText("重置卡", "Reset cards")) {
            UsageToggle(uText("显示可用重置卡", "Show reset credits"), $center.preferences.showResetCards,
                        uText("显示卡数与最早到期时间。", "Show the count and earliest expiration."))
            Divider()
            UsageToggle(uText("重置卡到账", "New reset credits"), $center.preferences.cardReceived)
            Divider()
            UsageToggle(uText("重置卡快过期提醒", "Expiring reset credits"), $center.preferences.cardExpiryEnabled)
            if center.preferences.cardExpiryEnabled {
                Divider()
                ForEach(center.preferences.cardExpiryHours.sorted(by: >), id: \.self) { hours in
                    UsageRow(uText("提前", "Before expiry")) {
                        let time = hours % 24 == 0 ? uText("\(hours / 24) 天", "\(hours / 24) days") : uText("\(hours) 小时", "\(hours) hours")
                        Text(time).monospacedDigit()
                        Button { center.preferences.cardExpiryHours.removeAll { $0 == hours } } label: {
                            Image(systemName: "minus.circle")
                        }.buttonStyle(.plain).help(uText("删除提醒时间", "Remove reminder"))
                    }
                    Divider()
                }
                UsageRow(uText("添加提醒时间…", "Add a reminder…")) {
                    Stepper(uText("\(expiry) 小时", "\(expiry) hours"), value: $expiry, in: 1...8760)
                    Button(uText("添加", "Add")) { center.preferences.cardExpiryHours.append(expiry) }
                        .disabled(center.preferences.cardExpiryHours.contains(expiry))
                }
            }
        }
    }

    private var autoReset: some View {
        let active = center.preferences.localCodexRefresh && center.codexSnapshot?.fingerprint.isEmpty == false
        return UsageGroup(uText("自动操作", "Automatic actions")) {
            UsageToggle(uText("自动使用快过期的重置卡", "Automatically use expiring reset credits"), Binding(get: { center.preferences.codexResetAutoUse }, set: { enabled in
                if enabled { showAutoConfirm = true }
                else {
                    center.preferences.codexResetAutoUse = false
                    center.preferences.codexResetAuthorizedID = ""
                }
            }), active ? uText("任一条件满足时使用一张 Codex 重置卡。接近零用量时跳过。", "Use one Codex credit when either condition applies. Skip near-zero usage.") :
                uText("开启 Codex CLI 用量连接并获取有效账号后可用。", "Connect a Codex CLI account first."))
                .disabled(!active && !center.preferences.codexResetAutoUse)
            if center.preferences.codexResetAutoUse {
                Divider()
                UsageRow(uText("卡片过期前", "Before expiry")) {
                    Stepper(uText("\(center.preferences.autoUseExpiryMinutes) 分钟", "\(center.preferences.autoUseExpiryMinutes) minutes"),
                            value: $center.preferences.autoUseExpiryMinutes, in: 5...1440, step: 5)
                }
                Divider()
                UsageRow(uText("周额度用到", "Weekly usage reaches")) {
                    Stepper("\(center.preferences.autoUseWeeklyPercent)%", value: $center.preferences.autoUseWeeklyPercent, in: 1...100)
                }
            }
        }
    }

    private var localActivity: some View {
        UsageGroup(uText("本地历史", "Local activity")) {
            DisclosureGroup(isExpanded: $showActivity) {
                ForEach(["claude", "codex", "dsh", "gemini", "opencode", "hermes", "pi", "ohmypi"], id: \.self) { provider in
                    Divider()
                    UsageToggle(UsageFormat.provider(provider), enable(.init(provider)))
                }
            } label: {
                Text(uText("按 Agent 统计 Token 和估算花费", "Tokens and estimated spend by agent")).font(.system(size: 13))
            }.padding(.vertical, 10)
        }
    }

    private var bindings: some View {
        UsageGroup(uText("Agent 绑定", "Agent bindings"), uText("自动模式下，顶部条跟随当前 Agent 绑定的账号或来源。",
                                                              "In automatic mode the header follows the account or source bound to the active agent.")) {
            DisclosureGroup(isExpanded: $showBindings) {
                ForEach(["codex", "claude", "antigravity", "cursor", "gemini", "dsh", "deepseek", "grok", "kimi", "kimicode", "glm", "zcode", "minimax", "hermes", "opencode", "pi", "devin"], id: \.self) { agent in
                    Divider()
                    UsageRow(agent == "antigravity" ? "Antigravity" : agent == "kimicode" ? "Kimi Code CLI" : UsageFormat.provider(agent)) {
                        Picker("", selection: Binding(get: { center.preferences.bindings[agent] ?? "" }, set: { target in
                            center.preferences.bindings[agent] = target.isEmpty ? nil : target
                        })) {
                            Text(uText("自动", "Auto")).tag("")
                            ForEach(options) { item in Text(item.name).tag(item.id) }
                            ForEach(center.readings.filter { !$0.account.isEmpty }) { value in
                                Text(value.name + " · " + center.accountTitle(value)).tag(value.id)
                            }
                        }.labelsHidden().frame(maxWidth: 205).accessibilityLabel(UsageFormat.provider(agent))
                    }
                }
            } label: {
                Text(uText("账号或来源", "Account or source")).font(.system(size: 13))
            }.padding(.vertical, 10)
        }
    }
}


public struct UsageGlanceSettingsView: View {
    @ObservedObject var center: UsageCenter
    public init(center: UsageCenter) { self.center = center }
    private var options: [SourceChoice] {
        var list: [SourceChoice] = [.init("claude", "Claude"), .init("codex", "Codex")]
        for reading in center.readings where !list.contains(where: { $0.id == reading.provider }) {
            let source = center.preferences.sources.first { $0.id == reading.provider }
            list.append(.init(reading.provider, source.map(center.sourceTitle) ?? reading.name))
        }
        return list
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            UsageRow(uText("显示方式", "Style")) {
                Picker("", selection: $center.preferences.menuBarStyle) {
                    ForEach(UsageMenuStyle.allCases, id: \.self) { style in Text(style.title).tag(style) }
                }.labelsHidden().frame(maxWidth: 205)
            }
            Divider()
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 125), alignment: .leading)], spacing: 8) {
                ForEach(options) { choice in
                    Toggle(choice.name, isOn: Binding(get: { center.preferences.menuBarProviders.contains(choice.id) }, set: { enabled in
                        center.preferences.menuBarProviders.removeAll { $0 == choice.id }
                        if enabled { center.preferences.menuBarProviders.append(choice.id) }
                    })).toggleStyle(.checkbox).font(.system(size: 12)).lineLimit(1)
                }
            }.padding(.vertical, 10)
            Text(uText("未指定服务时，跟随当前首选服务商。仅有一个额度窗口时只显示一个数值。", "With no services selected, follow your preferred provider. Plans with one limit show one value."))
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.bottom, 9)
        }.disabled(!center.preferences.enabled)
    }
}

private struct SourceIcon: View {
    let item: SourceChoice
    var body: some View {
        Group {
            switch item.id {
            case "claude":
                Canvas { painter, size in
                    var path = Path()
                    for i in 0..<13 {
                        let angle = Double(i) * 2 * Double.pi / 13
                        let radius = i % 3 == 1 ? 6.2 : 7.6
                        path.move(to: CGPoint(x: 8.5, y: 8.5))
                        path.addLine(to: CGPoint(x: 8.5 + cos(angle) * radius, y: 8.5 + sin(angle) * radius))
                    }
                    painter.stroke(path, with: .color(Color.providerTint("claude")), style: .init(lineWidth: 1.3, lineCap: .round))
                }
            case "codex":
                ZStack {
                    ForEach(0..<6) { i in
                        RoundedRectangle(cornerRadius: 4).stroke(.primary.opacity(0.85), lineWidth: 0.85)
                            .frame(width: 8, height: 10).offset(y: -2.7).rotationEffect(.degrees(Double(i) * 60))
                    }
                }
            case "agy":
                Canvas { painter, size in
                    var path = Path()
                    path.move(to: CGPoint(x: 1, y: 15))
                    path.addCurve(to: CGPoint(x: 8.5, y: 2.5), control1: CGPoint(x: 5.5, y: 10), control2: CGPoint(x: 6, y: 2.5))
                    path.addCurve(to: CGPoint(x: 16, y: 15), control1: CGPoint(x: 11, y: 2.5), control2: CGPoint(x: 11.5, y: 10))
                    path.addCurve(to: CGPoint(x: 1, y: 15), control1: CGPoint(x: 8, y: 6.5), control2: CGPoint(x: 8, y: 6.5))
                    painter.fill(path, with: .linearGradient(.init(colors: [.red,.yellow,.green,.cyan,.blue]), startPoint: CGPoint(x: 8.5, y: 3), endPoint: CGPoint(x: 8.5, y: 13)))
                }
            case "cursor": Image(systemName: "cube.fill").font(.system(size: 15)).foregroundStyle(.primary.opacity(0.9))
            default: ProviderIcon(id: item.id, symbol: item.custom?.symbol, side: 17)
            }
        }.frame(width: 17, height: 17).accessibilityHidden(true)
    }
}
