import ApplicationServices
import IslandCore
import ServiceManagement
import SwiftUI

struct SettingsGroup<Content: View>: View {
    let title: String
    var footnote: String = ""
    @ViewBuilder let content: () -> Content
    init(_ title: String, _ footnote: String = "", @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.footnote = footnote
        self.content = content
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !title.isEmpty { Text(title).font(.system(size: 13, weight: .semibold)).padding(.leading, 10) }
            VStack(alignment: .leading, spacing: 0) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .background(.primary.opacity(0.038), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.022)))
            if !footnote.isEmpty {
                Text(footnote).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(
                    horizontal: false, vertical: true
                ).padding(.horizontal, 2)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
struct PreferenceRow<Content: View>: View {
    let title: String
    var subtitle: String = ""
    var icon: String?
    @ViewBuilder let content: () -> Content
    init(_ title: String, _ subtitle: String = "", icon: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.content = content
    }
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let icon { Image(systemName: icon).font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 19) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(
                        horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 3)
            content().fixedSize(horizontal: true, vertical: false)
        }.frame(minHeight: 21).padding(.vertical, 8)
    }
}
struct SwitchRow: View {
    var title: String, subtitle: String
    @Binding var value: Bool
    init(_ title: String, _ value: Binding<Bool>, _ subtitle: String = "") {
        self.title = title
        self.subtitle = subtitle
        self._value = value
    }
    var body: some View {
        PreferenceRow(title, subtitle) {
            Toggle(title, isOn: $value).toggleStyle(.switch).labelsHidden().controlSize(.mini).accessibilityLabel(title)
        }
    }
}
struct RangeRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var suffix: String = " pt"
    var precision = 0
    var body: some View {
        PreferenceRow(title) {
            HStack(spacing: 8) {
                Slider(value: $value, in: range, step: step).controlSize(.small).frame(width: 132).accessibilityLabel(
                    title)
                Text(String(format: "%.*f", precision, value) + suffix).font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
            }
        }
    }
}
extension SettingsPage {
    var tileColor: Color {
        switch self {
        case .general: return .gray
        case .integrations: return .cyan
        case .display, .extensions, .filters: return .indigo
        case .notifications: return .red
        case .sound: return .green
        case .usage: return .pink
        case .shortcuts: return .purple
        case .ssh, .status: return .teal
        case .labs: return .orange
        case .companion: return Color(red: 0.91, green: 0.51, blue: 0.37)
        case .about: return .blue
        }
    }
}
struct IconTile: View {
    let icon: String
    var tint: Color
    var size: CGFloat = 22
    var body: some View {
        Image(systemName: icon)
            .font(.system(size: size * 0.50, weight: .semibold))
            .foregroundStyle(.white).frame(width: size, height: size)
            .background(
                LinearGradient(colors: [tint.opacity(0.85), tint], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.25, style: .continuous).strokeBorder(
                    .white.opacity(0.16), lineWidth: 0.5))
    }
}
struct SettingsRoot: View {
    @ObservedObject var model: IslandModel
    @State private var hovering: SettingsPage?
    @Namespace private var focus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    private func navigation(selected page: SettingsPage) -> Bool {
        if model.selectedPage == .filters { return page == .notifications }

        return model.selectedPage == page
    }
    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(spacing: 0) {
                Color.clear.frame(height: 41)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 2) {
                        ForEach(SettingsPage.allCases.filter { $0 != .filters }) { page in
                            if page == .shortcuts || page == .companion {
                                Text(page == .shortcuts ? tr("高级", "Advanced") : "Island")
                                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.leading, 12).padding(.top, 13).padding(.bottom, 4)
                            }
                            Button {
                                model.settings.recordingKey = nil
                                model.selectedPage = page
                            } label: {
                                HStack(spacing: 10) {
                                    IconTile(icon: page.icon, tint: page.tileColor)
                                    Text(page.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                    if page == .companion {
                                        Text("Beta").font(.system(size: 9, weight: .medium)).padding(.horizontal, 4)
                                            .padding(.vertical, 2)
                                            .foregroundStyle(.orange).background(
                                                .orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                                    }
                                    Spacer(minLength: 0)
                                }.padding(.horizontal, 8).frame(height: 32)
                                    .background {
                                        if navigation(selected: page) {
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .fill(.primary.opacity(0.112))
                                                .matchedGeometryEffect(id: "navigation", in: focus)
                                        } else {
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .fill(.primary.opacity(hovering == page ? 0.056 : 0))
                                        }
                                    }
                                    .onHover { inside in
                                        if inside { hovering = page } else if hovering == page { hovering = nil }
                                    }
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityAddTraits(navigation(selected: page) ? .isSelected : [])
                        }
                    }.padding(.horizontal, 8)
                        .animation(
                            reduceMotion || model.snapshot ? nil : .smooth(duration: 0.18), value: model.selectedPage
                        )
                        .animation(reduceMotion || model.snapshot ? nil : .easeOut(duration: 0.1), value: hovering)
                }
            }
            .frame(width: 180)
            .background(
                scheme == .dark ? Color.black.opacity(0.19) : Color.white.opacity(0.55),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(
                    .primary.opacity(0.09), lineWidth: 0.6)
            )
            .padding(.leading, 8).padding(.vertical, 8)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    if model.selectedPage == .filters {
                        Button {
                            model.selectedPage = .notifications
                        } label: {
                            Image(systemName: "chevron.left")
                        }.buttonStyle(.plain)
                    }
                    IconTile(icon: model.selectedPage.icon, tint: model.selectedPage.tileColor, size: 20)
                    Text(model.selectedPage.title).font(.system(size: 16, weight: .semibold))
                    Spacer()
                }.frame(height: 52)
                ScrollView {
                    VStack(alignment: .leading, spacing: 30) { pageContent }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 12).padding(.bottom, 28)
                }.id(model.selectedPage)
            }.padding(.trailing, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(scheme == .dark ? Color(white: 0.29) : Color(white: 0.947))
        .environment(\.locale, Locale(identifier: IslandText.language))
        .environment(\.layoutDirection, IslandText.language.hasPrefix("he") ? .rightToLeft : .leftToRight)
        .ignoresSafeArea()
    }
    @ViewBuilder private var pageContent: some View {
        switch model.selectedPage {
        case .general: GeneralSettings(model: model)
        case .display: DisplaySettings(model: model)

        case .filters: FilterSettings(model: model)
        case .shortcuts: KeySettings(model: model)
        case .labs: LabSettings(model: model)
        case .about: AboutSettings(model: model)
        case .status: StatusSettings(model: model)
        default: model.appSettings?(model.selectedPage)
        }
    }
}
struct StatusSettings: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        SettingsGroup(tr("本机状态", "Local status")) {
            PreferenceRow(
                tr("会话与审批", "Sessions and approvals"),
                tr("独立本机版本，无需激活。", "Standalone local build. No activation required.")
            ) {
                Text(model.settings.enabled ? tr("运行中", "Running") : tr("已暂停", "Paused")).foregroundStyle(
                    model.settings.enabled ? .green : .secondary)
            }
            Divider()
            PreferenceRow(tr("可见会话", "Sessions")) { Text("\(model.visible.count)").monospacedDigit() }
            Divider()
            PreferenceRow(tr("待处理请求", "Requests")) { Text("\(model.coordinator.awaiting)").monospacedDigit() }
            Divider()
            PreferenceRow(tr("未读完成", "Unread")) { Text("\(model.unread)").monospacedDigit() }
        }
        SettingsGroup(tr("功能检查", "Preview")) {
            ForEach(DemoScene.allCases) { scene in
                PreferenceRow(scene.label) { Button(tr("预览", "Preview")) { model.startDemo?(scene) } }
                if scene != DemoScene.allCases.last { Divider() }
            }
        }
        if !model.installationWarning.isEmpty {
            Label(
                model.installationWarning + " · " + tr("已移除的 Hook", "Removed hooks"),
                systemImage: "exclamationmark.triangle.fill"
            ).foregroundStyle(.orange)
            Button(tr("配置 Agent", "Configure agents")) { model.selectedPage = .integrations }
        }
        if !model.errorStatus.isEmpty { Text(model.errorStatus).foregroundStyle(.orange).textSelection(.enabled) }
    }
}
struct GeneralSettings: View {
    @ObservedObject var model: IslandModel
    @State private var hasAX = AXIsProcessTrusted()
    @State private var showReset = false
    var body: some View {
        SettingsGroup(tr("系统", "System")) {
            PreferenceRow(tr("登录时打开", "Launch at login")) {
                Toggle(
                    tr("登录时打开", "Launch at login"),
                    isOn: Binding(get: { model.settings.openAtLogin }, set: { model.changeLoginState?($0) })
                )
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
            }
            Divider()
            PreferenceRow(tr("App 语言", "Language")) {
                Picker("", selection: $model.settings.language) {
                    Text(tr("跟随系统", "System")).tag("auto")
                    Text("简体中文").tag("zh-Hans")
                    Text("繁體中文").tag("zh-Hant")
                    Text("English").tag("en")
                    Text("日本語").tag("ja")
                    Text("한국어").tag("ko")
                    Text("Français").tag("fr")
                    Text("Português (Brasil)").tag("pt-BR")
                    Text("Русский").tag("ru")
                    Text("Deutsch").tag("de")
                    Text("עברית").tag("he")
                    Text("Español (Latinoamérica)").tag("es-419")
                }.labelsHidden().pickerStyle(.menu).buttonStyle(.borderless)
            }
        }
        SettingsGroup(tr("展开", "Expansion")) {
            SwitchRow(tr("悬停时展开面板", "Expand on hover"), $model.settings.expandHover)
            if model.settings.expandHover {
                Divider()
                VStack(spacing: 3) {
                    HStack {
                        Text(tr("悬停延迟", "Hover delay"))
                        Spacer()
                        Text(String(format: "%.2fs", model.settings.hoverDelay)).font(
                            .system(size: 12, design: .monospaced)
                        )
                        .padding(.vertical, 3).padding(.horizontal, 9)
                        .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
                    }
                    Slider(value: $model.settings.hoverDelay, in: 0...0.75, step: 0.05)
                        .accessibilityLabel(tr("悬停延迟", "Hover delay"))
                }.padding(.vertical, 15)
            }
            Divider()
            SwitchRow(tr("智能抑制", "Smart suppression"), $model.settings.smartSuppression)
                .help(tr("正在查看对应终端标签时不自动展开。", "Keep the panel closed if the matching tab is already in front."))
        }
        SettingsGroup(tr("显隐", "Visibility")) {
            SwitchRow(tr("全屏时隐藏", "Hide in full screen"), $model.settings.hideFullScreen)
            Divider()
            SwitchRow(tr("空闲时自动隐藏", "Hide when idle"), $model.settings.autoHide)
                .help(tr("30 秒无活动后隐藏", "Hide after 30 seconds of inactivity"))
        }
        SettingsGroup(tr("收起", "Dismissal")) {
            SwitchRow(tr("鼠标离开时自动收起", "Collapse when the pointer leaves"), $model.settings.autoCollapse)
            Divider()
            PreferenceRow(tr("自动提醒停留时长", "Keep reminders open")) {
                Picker("", selection: displayBinding(\.dwell)) {
                    ForEach([2, 3, 5, 8, 10, 15, 30, 60], id: \.self) { h in Text("\(h)s").tag(Double(h)) }
                    Text(tr("手动收起", "Until dismissed")).tag(0.0)
                }.labelsHidden().buttonStyle(.borderless)
            }
            Divider()
            SwitchRow(tr("面板外点击立即收起自动提醒", "Dismiss reminders when clicking outside"), displayBinding(\.dismissOutside))
            Divider()
            PreferenceRow(tr("空闲会话自动清理", "Clear idle sessions")) {
                Picker("", selection: $model.settings.cleanupHours) {
                    Text(tr("永不清理", "Never")).tag(0.0)
                    Text(tr("30 分钟", "30 minutes")).tag(0.5)
                    ForEach([1, 2, 4, 8, 24], id: \.self) { h in Text(tr("\(h) 小时", "\(h)h")).tag(Double(h)) }
                }.labelsHidden().buttonStyle(.borderless)
            }
        }
        SettingsGroup(tr("交互", "Interaction")) {
            SwitchRow(tr("禁用点击跳转", "Disable click to jump"), $model.settings.disableJump)
            Divider()
            SwitchRow(tr("在这台 Mac 上显示灵动岛", "Show the island on this Mac"), $model.settings.showIsland)
        }

        SettingsGroup(tr("跳转权限", "Permissions")) {
            PreferenceRow(
                tr("辅助功能", "Accessibility"),
                hasAX
                    ? tr("已允许定位终端标签页和窗口。", "Allowed to locate terminal tabs and windows.")
                    : tr("允许后可定位对应的窗口和标签页。", "Enable to focus individual windows and tabs."), icon: "accessibility"
            ) {
                if hasAX {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button(tr("打开系统设置", "Open Settings")) {
                        if let url = URL(
                            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                        {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
        }.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasAX = AXIsProcessTrusted()
        }
        SettingsGroup(tr("会话来源", "Session sources")) {
            SwitchRow(
                tr("读取本机会话记录", "Read local session logs"), $model.settings.monitorLogs,
                tr(
                    "自动跟踪当前用户的编码会话。停用后仍可通过已连接的 Hook 收到事件。",
                    "Follow recent local agent activity. Connected hooks continue to work when this is off."))
            Divider()
            PreferenceRow(
                tr("配置 Agent", "Configure agents"),
                tr("管理工具、插件和自定义 CLI 目录。", "Manage tools, plugins and additional CLI folders.")
            ) {
                Button(tr("管理…", "Manage…")) { model.selectedPage = .integrations }
            }
            Divider()
            PreferenceRow(tr("移除所有本地自动配置", "Remove local integrations")) {
                Button(tr("移除…", "Remove…"), role: .destructive) { showReset = true }
            }
        }.alert(tr("移除 Island 写入的集成？", "Remove integrations added by Island?"), isPresented: $showReset) {
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("移除", "Remove"), role: .destructive) { model.unlinkAll?() }
        } message: {
            Text(tr("保留其他工具的配置和远程主机。", "Other tools’ settings and remote hosts will be preserved."))
        }
        if !model.errorStatus.isEmpty {
            Text(model.errorStatus).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
        }
    }

    private func displayBinding<T>(_ key: WritableKeyPath<DisplayUsage, T>) -> Binding<T> {
        Binding(
            get: { model.displayUsage[keyPath: key] },
            set: {
                model.displayUsage[keyPath: key] = $0
                model.changeDisplayUsage?(model.displayUsage)
            })
    }
}
