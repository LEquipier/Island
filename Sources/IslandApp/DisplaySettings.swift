import IslandCore
import SwiftUI

struct DisplaySettings: View {
    @ObservedObject var model: IslandModel
    @State private var previewPets = false
    private var s: IslandSettings { model.settings }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var compactPreview: some View {
        let width = model.geometry.compactWidth + 2 * model.geometry.topRadius
        let height = model.geometry.height
        let contour = IslandContour(attached: model.geometry.isNotched, shoulder: model.geometry.topRadius, radius: 12)
        return GeometryReader { proxy in
            HStack(spacing: 4) {
                PixelPet(phase: model.leadingTask?.phase ?? .idle, tool: model.leadingTask?.current.activityTool ?? "", provider: model.leadingTask?.current.providerPet ?? .island, animated: model.allowsMotion)
                if !s.compact {
                    Text(model.leadingTask?.current.status ?? tr("等待中", "Idle"))
                        .font(.system(size: 10, weight: .semibold)).lineLimit(1)
                }
                Spacer(minLength: 0)
                if model.compactHasUsage { model.header?(true) }
                Text("\(model.activeCount)").font(.system(size: 11, weight: .bold)).monospacedDigit()
                if !s.compact && !model.compactHasUsage {
                    Text(model.activeCount == 1 ? tr("个会话", "session") : tr("个会话", "sessions"))
                        .font(.system(size: 10)).lineLimit(1)
                }
            }
            .foregroundStyle(.white).padding(.horizontal, s.compact ? 14 : 18)
            .frame(width: width, height: height)
            .background(contour.fill(.black))
            .scaleEffect(min(1, (proxy.size.width - 8) / max(1, width)), anchor: .top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, model.geometry.topInset)
            .animation(reduceMotion || !model.allowsMotion ? nil : .smooth(duration: 0.22), value: width)
        }
    }
    var body: some View {
        SettingsGroup(tr("刘海", "Notch")) {
            ZStack(alignment: .top) {
                BeamWallpaper()
                compactPreview
            }.frame(height: 100)
                .overlay(alignment: .bottomTrailing) {
                    Button {
                        model.startDemo?(.overview)
                    } label: {
                        Label(tr("交互预览", "Interactive preview"), systemImage: "play.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 11).padding(.vertical, 5)
                            .foregroundStyle(.white).background(.black.opacity(0.55), in: Capsule())
                    }.buttonStyle(.plain).padding(9)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10)).padding(.vertical, 10)
            Divider()
            HStack(spacing: 8) {
                styleChoice(true, tr("简洁", "Clean"), tr("给菜单栏图标让路", "More room for menu items"))
                styleChoice(false, tr("详细", "Detailed"), tr("会话标题和状态一目了然", "See the session and status"))
            }.padding(.vertical, 10)
            Divider()
            PreferenceRow(tr("像素角色", "Pixel characters"),
                          tr("按模型自动匹配，未知模型跟随工具。", "Follows the model, then the tool when unknown.")) {
                Button(tr("预览动效", "Preview motion")) { previewPets = true }
                    .popover(isPresented: $previewPets) { ProviderPetGallery() }
            }
            Divider()
            SwitchRow(
                tr("收起时显示用量", "Show usage when collapsed"),
                Binding(
                    get: { model.displayUsage.showCollapsed },
                    set: {
                        model.displayUsage.showCollapsed = $0
                        model.changeDisplayUsage?(model.displayUsage)
                    }))
            Divider()
            PreferenceRow(tr("显示器", "Display")) {
                Picker("", selection: $model.settings.screen) {
                    Text(tr("主显示器", "Main display")).tag("main")
                    Text(tr("跟随焦点", "Follow focus")).tag("focus")
                    ForEach(model.displayNames, id: \.0) { id, name in Text(name).tag(id) }
                }.labelsHidden().buttonStyle(.borderless)
            }
        }
        SettingsGroup(tr("菜单栏", "Menu bar")) {
            SwitchRow(
                tr("在菜单栏显示用量", "Show usage in menu bar"),
                Binding(
                    get: { model.displayUsage.showInMenu },
                    set: {
                        model.displayUsage.showInMenu = $0
                        model.changeDisplayUsage?(model.displayUsage)
                    }), tr("每个服务各有一个图标。点按打开岛，右键有更多选项。", "Click to open Island. Right-click for more options."))
            if model.displayUsage.showInMenu {
                Divider()
                model.glanceSettings?()
            }
        }

        SettingsGroup(tr("面板外观", "Appearance")) {
            PreferenceRow(tr("展开面板", "Expanded panel")) {
                Picker("", selection: $model.settings.glass) {
                    Text(tr("纯黑", "Black")).tag(false)
                    Text("Liquid Glass").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 190)
            }
            if s.glass {
                Divider()
                RangeRow(
                    title: tr("玻璃程度", "Glass level"), value: $model.settings.transparency, range: 0...1, step: 0.01,
                    suffix: "", precision: 2)
                Divider()
                RangeRow(
                    title: tr("可读性", "Readability"), value: $model.settings.readability, range: 0...1, step: 0.01,
                    suffix: "", precision: 2)
            }
        }
        SettingsGroup(tr("面板尺寸", "Panel dimensions")) {
            PreferenceRow(tr("内容字体大小", "Content font size")) {
                Picker("", selection: $model.settings.fontSize) {
                    ForEach(9...18, id: \.self) { n in
                        Text("\(n)pt" + (n == 11 ? tr("（默认）", " (default)") : "")).tag(Double(n))
                    }
                }.labelsHidden().buttonStyle(.borderless)
            }
            Divider()
            RangeRow(title: tr("最大面板宽度", "Maximum width"), value: $model.settings.width, range: 390...1050, step: 10)
            Divider()
            RangeRow(title: tr("最大面板高度", "Maximum height"), value: $model.settings.height, range: 200...1200, step: 10)
            Divider()
            RangeRow(
                title: tr("完成卡片高度", "Completion height"), value: $model.settings.completionHeight, range: 80...720,
                step: 10)
            Divider()

        }
        SettingsGroup(tr("会话卡片", "Session cards")) {
            SwitchRow(tr("显示项目名称", "Project name"), $model.settings.projectName)
            Divider()
            SwitchRow(tr("显示工作树", "Worktree"), $model.settings.showBranch)
            Divider()
            SwitchRow(tr("用图标显示 Agent", "Agent icons"), $model.settings.showAgentIcon)
            Divider()
            SwitchRow(tr("用图标显示终端", "Terminal icons"), $model.settings.showHostIcon)
            Divider()
            SwitchRow(tr("显示 AI 模型", "AI model"), $model.settings.showModel)
            Divider()
            SwitchRow(tr("显示推理强度", "Reasoning effort"), $model.settings.showEffort)
            Divider()
            SwitchRow(tr("显示输出速度", "Output speed"), $model.settings.showOutputSpeed)
            Divider()
            SwitchRow(tr("显示 Agent 活动详情", "Activity details"), $model.settings.showDetail)
            Divider()
            SwitchRow(tr("显示任务清单", "Task lists"), $model.settings.showTasks)
            Divider()
            SwitchRow(
                tr("显示子 Agent", "Subagents"), $model.settings.showChildren,
                tr("收起明细时仍显示数量和待处理请求。", "Counts and requests remain visible when details are hidden."))
            Divider()
            SwitchRow(
                tr("显示后台任务", "Background tasks"), $model.settings.showBackground,
                tr("列出会话启动的命令及本地服务端口。", "Show running commands and local ports under each session."))
        }
        SettingsGroup(
            tr("微调", "Fine tuning"), tr("设为 0 使用 macOS 检测到的刘海尺寸。", "Set to 0 to use the size detected by macOS.")
        ) {
            RangeRow(title: tr("刘海宽度", "Notch width"), value: $model.settings.customNotchWidth, range: 0...380)
            Divider()
            RangeRow(title: tr("刘海高度", "Notch height"), value: $model.settings.customNotchHeight, range: 0...68)
            Divider()
            SwitchRow(tr("贴合内建刘海", "Attach to the built-in notch"), $model.settings.dynamicFusion)
            Divider()
            PreferenceRow(tr("重置外观", "Restore appearance")) {
                Button(tr("恢复默认", "Reset")) {
                    let d = IslandSettings()
                    var updated = model.settings
                    updated.width = d.width
                    updated.height = d.height
                    updated.fontSize = d.fontSize
                    updated.completionHeight = d.completionHeight
                    updated.customNotchHeight = 0
                    updated.customNotchWidth = 0
                    updated.readability = d.readability
                    updated.transparency = d.transparency
                    updated.glass = d.glass
                    updated.compact = d.compact
                    updated.dynamicFusion = true
                    model.settings = updated
                }
            }
        }
    }
    private func styleChoice(_ compact: Bool, _ name: String, _ description: String) -> some View {
        Button {
            model.settings.compact = compact
        } label: {
            VStack(spacing: 4) {
                HStack(spacing: 3) {
                    Circle().fill(.green.opacity(0.7)).frame(width: 4, height: 4)
                    if !compact { Capsule().fill(.primary.opacity(0.34)).frame(width: 15, height: 3) }
                    Spacer()
                    Text(compact ? "2" : "2 sess").font(.system(size: 6.5, weight: .medium))
                }.padding(.horizontal, 5)
                    .frame(width: compact ? 56 : 96, height: 16)
                    .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                Text(name).font(.system(size: 11.5, weight: .semibold))
                Text(description).font(.system(size: 9.5)).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity).frame(height: 70)
                .foregroundStyle(.primary.opacity(compact == s.compact ? 1 : 0.55))
                .background(.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10).strokeBorder(
                        compact == s.compact ? Color.accentColor : .primary.opacity(0.1),
                        lineWidth: compact == s.compact ? 1.5 : 0.6)
                )
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// Original radial bands used in Display and the welcome tour.
struct BeamWallpaper: View {
    var body: some View {
        Canvas { ctx, size in
            let colours: [Color] = [
                Color(red: 0.047, green: 0.20, blue: 0.59), Color(red: 0.02, green: 0.40, blue: 0.78),
                Color(red: 0.19, green: 0.47, blue: 0.86), Color(red: 0.44, green: 0.45, blue: 0.76),
                Color(red: 0.76, green: 0.48, blue: 0.60), Color(red: 1, green: 0.62, blue: 0.35),
                Color(red: 1, green: 0.75, blue: 0.42), Color(red: 0.49, green: 0.45, blue: 0.74),
                Color(red: 0.014, green: 0.42, blue: 0.82),
            ]
            let origin = CGPoint(x: size.width * 0.56, y: -size.height * 0.39)
            let r = 1.8 * max(size.width, size.height)
            ctx.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .linearGradient(
                    .init(colors: colours), startPoint: .zero, endPoint: .init(x: size.width, y: size.height)))
            for n in 0..<56 {
                let angle = Double(n) * Double.pi / 56
                var ray = Path()
                ray.move(to: origin)
                ray.addLine(to: .init(x: origin.x + r * cos(angle), y: origin.y + r * sin(angle)))
                ray.addLine(to: .init(x: origin.x + r * cos(angle + 0.057), y: origin.y + r * sin(angle + 0.057)))
                ray.closeSubpath()
                let index = max(0, min(8, Int((1 - angle / Double.pi) * 10.6 - 1)))
                let tint: Color =
                    n % 4 == 0 ? .white.opacity(0.13) : n % 3 == 0 ? .black.opacity(0.09) : colours[index].opacity(0.05)
                ctx.fill(
                    ray,
                    with: .linearGradient(
                        .init(colors: [colours[index], colours[index].opacity(0.72)]), startPoint: origin,
                        endPoint: .init(x: origin.x, y: size.height)))
                ctx.fill(ray, with: .color(tint))
            }
        }
    }
}

struct KeySettings: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        SettingsGroup(tr("修饰键", "Modifier")) {
            PreferenceRow(tr("修饰键", "Modifier")) {
                Picker("", selection: $model.settings.panelModifier) {
                    Text("⌃ Control").tag("control")
                    Text("⌘ Command").tag("command")
                    Text("⌥ Option").tag("option")
                }.labelsHidden().buttonStyle(.borderless)
            }
        }
        SettingsGroup(tr("全局快捷键", "Global shortcuts")) {
            SwitchRow(
                tr("启用键盘快捷键", "Enable shortcuts"), $model.settings.shortcuts,
                tr("关闭后会保留已设置的键位。", "Disabling shortcuts preserves your saved keys."))
            Divider()
            PreferenceRow(
                tr("打开切换器", "Open switcher"),
                tr(
                    "轻按一次，用 ↑ ↓ 选择，回车跳转。按住修饰键重复按下可循环，松开后跳转。",
                    "Press once to select with the arrows, then Return. Hold the modifier and repeat to cycle, release to jump."
                )
            ) {
                globalRecorder("switch", model.settings.switchKey, active: model.settings.switchShortcutActive)
            }
            Divider()
            SwitchRow(
                tr("反向切换", "Reverse switcher"), $model.settings.reverseSwitcher,
                tr(
                    "切换器打开时，加按 ⇧ 或使用同一修饰键加 ` 反向切换。",
                    "In the switcher, add Shift or use the same modifier with ` to cycle backward."))
            Divider()
            PreferenceRow(tr("显示 / 切换用量", "Show or cycle usage")) {
                globalRecorder("usage", model.settings.usageKey, active: model.settings.usageShortcutActive)
            }
            Divider()
            PreferenceRow(tr("收起面板", "Collapse"), tr("仅在面板展开时生效。", "Only when the panel is open.")) { keycap("esc") }
        }
        if model.shortcutConflict {
            Label(
                tr("快捷键已被占用，请改用其他组合。", "Another app already uses this shortcut."),
                systemImage: "exclamationmark.triangle.fill"
            ).foregroundStyle(.orange)
        }
        SettingsGroup(
            tr("面板快捷键", "Panel shortcuts"),
            tr("展开面板后，按住修饰键可显示操作提示。", "Hold the modifier while the panel is open to see key hints.")
        ) {
            ForEach(PanelAction.allCases, id: \.self) { action in
                PreferenceRow(action.name) {
                    HStack(spacing: 5) {
                        Text(model.settings.modifierName).font(.system(size: 12, weight: .semibold)).padding(4)
                            .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
                        Text("+").foregroundStyle(.secondary)
                        Button {
                            listen(action.rawValue)
                        } label: {
                            keycap(
                                model.settings.recordingKey == action.rawValue
                                    ? tr("按键…", "Key…") : KeyChord(model.settings.code(action), []).name)
                        }.buttonStyle(.plain).disabled(!model.settings.shortcuts)
                    }
                }
                Divider()
            }
            PreferenceRow(tr("选择选项", "Pick option")) { keycap(model.settings.modifierName + "1 … 9") }
            Divider()
            PreferenceRow(tr("切换会话", "Navigate")) { keycap(model.settings.modifierName + "↑ ↓") }
        }
        HStack {
            Spacer()
            Button(tr("恢复默认快捷键", "Reset shortcuts")) {
                var settings = model.settings
                settings.switchKey = .switcher
                settings.usageKey = .usage
                settings.usageShortcutActive = true
                settings.switchShortcutActive = true
                settings.panelBindings = [:]
                settings.panelModifier = "control"
                settings.recordingKey = nil
                model.settings = settings
            }
        }
    }
    private func listen(_ field: String) {
        model.settings.recordingKey = model.settings.recordingKey == field ? nil : field
    }
    private func keycap(_ value: String) -> some View {
        Text(value).font(.system(size: 12, weight: .medium)).frame(minWidth: 30, minHeight: 22)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.primary.opacity(0.09)))
    }
    private func globalRecorder(_ field: String, _ chord: KeyChord, active: Bool) -> some View {
        HStack(spacing: 5) {
            Button {
                listen(field)
            } label: {
                Text(
                    model.settings.recordingKey == field
                        ? tr("按下组合键…", "Type shortcut…") : active ? chord.name : tr("录制快捷键", "Record shortcut")
                )
                .font(.system(size: 12, weight: .medium)).frame(minWidth: 29)
            }.buttonStyle(.plain)
            if active {
                Button {
                    if field == "usage" {
                        model.settings.usageShortcutActive = false
                    } else {
                        model.settings.switchShortcutActive = false
                    }
                    model.settings.recordingKey = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain)
            }
        }.padding(.vertical, 6).padding(.horizontal, 8)
            .background(.primary.opacity(0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.08)))
            .disabled(!model.settings.shortcuts)
    }
}

/// Only animate the eight visible examples, and only while the popover is open.
struct ProviderPetGallery: View {
    @State private var page = 0
    @State private var activity = 0
    private let providers = ProviderPet.allCases.filter { $0 != .island }
    private var pages: Int { (providers.count + 7) / 8 }
    private var tool: String { activity == 1 ? "Edit" : activity == 2 ? "Bash" : "" }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text(tr("像素角色", "Pixel characters")).font(.headline)
                Spacer()
                Button { page = (page + pages - 1) % pages } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel(tr("上一页", "Previous page"))
                Text("\(page + 1) / \(pages)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Button { page = (page + 1) % pages } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel(tr("下一页", "Next page"))
            }.buttonStyle(.borderless)
            Picker(tr("状态", "Status"), selection: $activity) {
                Text(tr("思考", "Thinking")).tag(0)
                Text(tr("写入", "Writing")).tag(1)
                Text(tr("执行", "Running")).tag(2)
                Text(tr("审批", "Approval")).tag(3)
            }.labelsHidden().pickerStyle(.segmented)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 18) {
                ForEach(providers.dropFirst(page * 8).prefix(8), id: \.self) { provider in
                    VStack(spacing: 10) {
                        PixelPet(phase: activity == 3 ? .approval : .working, tool: tool, provider: provider, scale: 1.6)
                        Text(provider.rawValue).font(.system(size: 11, weight: .medium))
                            .lineLimit(1).minimumScaleFactor(0.82)
                    }.frame(maxWidth: .infinity).foregroundStyle(.white)
                }
            }
            .padding(.vertical, 17)
            .background(Color(white: 0.04), in: RoundedRectangle(cornerRadius: 12))
        }.padding(16).frame(width: 384)
    }
}
