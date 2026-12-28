import AppKit
import IslandCore
import SwiftUI

@MainActor private final class SettingsWindow: NSWindow {
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { performClose(nil) } else { super.keyDown(with: event) }
    }
}

@MainActor final class IslandWindows: NSObject, NSWindowDelegate {
    let model: IslandModel
    var settingsWindow: NSWindow?
    var onboardingWindow: NSWindow?
    var demoWindow: NSWindow?
    var followUps = [String: NSWindow]()
    var artifactWindow: NSWindow?
    private var demoState: IslandModel?
    var setupDemo: ((IslandModel) -> Void)?
    init(model: IslandModel) { self.model = model }
    private func window<V: View>(title: String, size: NSSize, content: V) -> NSWindow {
        let win = SettingsWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        win.title = title
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.toolbarStyle = .unifiedCompact
        win.isMovableByWindowBackground = true
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.tabbingMode = .disallowed
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        win.contentView = host
        win.setContentSize(size)
        win.center()
        return win
    }
    private func bringForward(_ win: NSWindow) {
        if win.isMiniaturized { win.deminiaturize(nil) }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
    func settings(_ page: SettingsPage) {
        if model.mode.expanded && !model.pinsPanel { model.collapse() }
        model.selectedPage = page
        if settingsWindow == nil {
            settingsWindow = window(
                title: "Island · " + tr("设置", "Settings"), size: .init(width: 720, height: 680),
                content: SettingsRoot(model: model))
            settingsWindow?.setFrameAutosaveName("IslandSettingsWindow-v1")
        }
        if let settingsWindow { bringForward(settingsWindow) }
    }
    func tour() {
        if onboardingWindow == nil {
            let content = TourView(model: model) { [weak self] in
                self?.model.settings.launchGuide = false
                self?.onboardingWindow?.close()
            }
            onboardingWindow = window(title: "Island", size: .init(width: 440, height: 643), content: content)
        }
        if let onboardingWindow { bringForward(onboardingWindow) }
    }
    func preview(_ scene: DemoScene) {
        if demoWindow == nil {
            let m = IslandModel(preview: true)
            m.animatesDemo = true
            m.openSettings = { [weak self] page in self?.settings(page) }
            let content = Demonstration(model: m)
            let win = window(
                title: "Island · " + tr("交互预览", "Interactive preview"), size: .init(width: 760, height: 616),
                content: content)
            demoWindow = win
            demoState = m
        }
        if let m = demoState, let demoWindow {
            m.configureDemo(from: model)
            setupDemo?(m)
            scene.seed(m)
            bringForward(demoWindow)
        }
    }
    #if canImport(IslandCompanion)
    func previewFile(_ ref: String, event: IslandEvent) {
        if !model.pinsPanel { model.collapse() }
        let view = ArtifactPreview(event: event, ref: ref) { [weak self] in
            if let self { LocalServices.reveal(path: ref, event: event, model: self.model) }
        }
        if let existing = artifactWindow {
            existing.contentView = NSHostingView(rootView: view)
            bringForward(existing)
        } else {
            let win = window(title: "Island", size: .init(width: 720, height: 530), content: view)
            win.styleMask.insert(.resizable)
            win.minSize = NSSize(width: 450, height: 340)
            artifactWindow = win
            bringForward(win)
        }
    }
    #endif
    func followUp(_ event: IslandEvent, send: @escaping (String) async throws -> String, cancel: @escaping () -> Void) {
        if let present = followUps[event.key] {
            bringForward(present)
            return
        }
        let content = FollowUpView(
            event: event, submit: send, cancel: cancel, dismiss: { [weak self] in self?.followUps[event.key]?.close() })
        let win = window(title: tr("继续追问", "Follow up"), size: .init(width: 488, height: 435), content: content)
        followUps[event.key] = win
        bringForward(win)
    }
    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if win == artifactWindow { artifactWindow = nil }
        followUps = followUps.filter { $0.value !== win }
        if win == settingsWindow {
            model.settings.recordingKey = nil
            settingsWindow = nil
        } else if win == onboardingWindow {
            model.settings.launchGuide = false
            onboardingWindow = nil
        } else if win == demoWindow {
            demoState?.pendingReplay = nil
            demoState?.coordinator.finish()
            demoState = nil
            demoWindow = nil
        }
        if settingsWindow == nil && onboardingWindow == nil && demoWindow == nil && followUps.isEmpty
            && artifactWindow == nil
        {
            DispatchQueue.main.async {
                if self.settingsWindow == nil && self.onboardingWindow == nil && self.demoWindow == nil
                    && self.followUps.isEmpty && self.artifactWindow == nil
                {
                    NSApp.setActivationPolicy(.accessory)
                }
            }
        }
    }
}

struct Demonstration: View {
    @ObservedObject var model: IslandModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var selection: Binding<DemoScene> {
        Binding(get: { model.demoScene ?? .overview }, set: { $0.seed(model) })
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(tr("交互预览", "Interactive preview")).font(.system(size: 14, weight: .semibold)).padding(.leading, 70)
                Spacer()
                Picker("", selection: selection) {
                    ForEach(DemoScene.allCases) { s in Text(s.label).tag(s) }
                }.frame(width: 172).labelsHidden()
                Button {
                    if model.mode.expanded {
                        model.pendingReplay = nil
                        model.collapse()
                    } else if selection.wrappedValue == .compact {
                        model.expand()
                    } else {
                        selection.wrappedValue.seed(model)
                    }
                } label: {
                    Image(
                        systemName: model.mode.expanded
                            ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }.help(model.mode.expanded ? tr("收起面板", "Collapse") : tr("查看会话", "Show sessions"))
                Button {
                    model.replayDemo(reduceMotion: reduceMotion)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }.help(tr("重播", "Replay"))
            }.padding(.horizontal, 16).frame(height: 51)
            ZStack(alignment: .top) {
                BeamWallpaper()
                NotchView(model: model)
                    .animation(
                        reduceMotion || !model.allowsMotion ? nil : .smooth(duration: 0.22), value: model.demoScene)
            }.clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 16)
            Text(tr("演示数据 · 这里的操作不会发送给真实会话", "Sample data · Actions here do not reach real sessions"))
                .font(.caption).foregroundStyle(.secondary).padding(.vertical, 10)
        }.ignoresSafeArea()
    }
}

struct TourView: View {
    @ObservedObject var model: IslandModel
    let finish: () -> Void
    @State private var step = 0
    @State private var scene = 0
    @State private var detected = [GuideAgent]()
    @State private var loadingAgents = true
    @State private var agentRevision = 0
    @State private var selected: Set<String> = []
    @State private var error = ""
    @State private var installing = false
    @State private var trusted = AXIsProcessTrusted()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var sample = IslandModel(preview: true)
    private let scenes: [DemoScene] = [.overview, .approval, .completion, .switcher]
    private var title: String {
        switch step {
        case 0:
            return [
                tr("所有 AI 会话，汇集灵动岛", "All your AI sessions at a glance"),
                tr("不用切窗口，就能批准", "Approve without switching windows"), tr("任务一完成，马上就知道", "Know when work is done"),
                tr("点一下，回到工作现场", "Jump back with one click"),
            ][scene]
        case 1: return tr("选要接入的 Agent", "Choose your agents")
        case 2: return tr("让跳转直达窗口", "Jump to the right window")
        default: return tr("准备登岛？", "Ready to go?")
        }
    }
    private var subtitle: String {
        switch step {
        case 0:
            return [
                tr("跟踪终端、编辑器和桌面应用里的工作进度。", "Follow work in your terminal, editor and desktop apps."),
                tr("先看请求和代码改动，再决定是否允许。", "Read requests and review changes before allowing them."),
                tr("在灵动岛阅读任务结果和产物。", "Review the result and artifacts in the island."),
                tr("按快捷键打开切换器，选择对应的会话。", "Use the switcher to return to the right session."),
            ][scene]
        case 1: return tr("自动监控已开启。只为勾选的工具安装 Hook。", "Local monitoring is on. Only selected tools receive hooks.")
        case 2: return tr("辅助功能权限用于定位具体标签、分栏和窗口。", "Accessibility helps locate individual tabs, panes and windows.")
        default:
            return tr(
                "新会话会自动出现。已安装 Hook 的终端请重新启动会话。",
                "New sessions appear automatically. Restart sessions after installing hooks.")
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if step > 0 {
                    Button {
                        step -= 1
                    } label: {
                        Image(systemName: "chevron.left").frame(width: 26, height: 26)
                    }.buttonStyle(.plain).disabled(installing)
                }
                Spacer()
                if step != 3 {
                    Button(tr("跳过", "Skip")) { finish() }.buttonStyle(.plain).foregroundStyle(.secondary).disabled(
                        installing)
                }
            }.padding(.top, 12).padding(.leading, 76).padding(.trailing, 24).frame(height: 46)
            if step == 0 {
                ZStack(alignment: .top) {
                    BeamWallpaper()
                    NotchView(model: sample).frame(width: 680, height: 490, alignment: .top).scaleEffect(
                        0.52, anchor: .top
                    )
                    .frame(width: 380, height: 260, alignment: .top).allowsHitTesting(false)
                    VStack {
                        Spacer()
                        HStack(spacing: 5) {
                            ForEach(scenes.indices, id: \.self) { n in
                                Button {
                                    scene = n
                                } label: {
                                    Capsule().fill(.white.opacity(n == scene ? 1 : 0.5)).frame(
                                        width: n == scene ? 18 : 6, height: 6)
                                }.buttonStyle(.plain).accessibilityLabel(scenes[n].label)
                            }
                        }.padding(.bottom, 15)
                    }
                }.frame(width: 384, height: 266).clipShape(RoundedRectangle(cornerRadius: 18))
                    .padding(.top, 12)
            } else if step == 3 {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 110, height: 110).padding(.top, 22)
            } else {
                Image(systemName: step == 1 ? "square.stack.3d.up.fill" : "macwindow.on.rectangle")
                    .font(.system(size: 38, weight: .medium)).foregroundStyle(.tint)
                    .frame(width: 78, height: 78).background(
                        .tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 20)
                    ).padding(.top, 16)
            }
            Text(title).font(.system(size: 23, weight: .bold)).multilineTextAlignment(.center).padding(.top, 26)
                .padding(.horizontal, 22)
            Text(subtitle).font(.system(size: 13.5)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .padding(.top, 9).padding(.horizontal, 32).fixedSize(horizontal: false, vertical: true)
            if step == 1 {
                ScrollView {
                    VStack(spacing: 1) {
                        if loadingAgents {
                            ProgressView().controlSize(.small).padding(.vertical, 28)
                        } else if detected.isEmpty {
                            Text(
                                tr("暂无已检测到的工具。以后可以在设置中添加。", "No supported clients detected. Add one in Settings later.")
                            ).font(.callout).foregroundStyle(.secondary).padding(.vertical, 28)
                        }
                        ForEach(detected) { agent in
                            HStack(spacing: 12) {
                                Text(agent.name).fontWeight(.medium)
                                Spacer()
                                Text(
                                    agent.installed
                                        ? tr("已配置", "Connected")
                                        : (agent.conflict
                                            ? tr("已有其他 Hook", "Other hook active")
                                            : (agent.canApprove ? tr("可审批", "Approvals") : tr("查看", "Monitor")))
                                )
                                .font(.caption).foregroundStyle(.secondary)
                                Toggle(
                                    "",
                                    isOn: Binding(
                                        get: { selected.contains(agent.id) || agent.installed },
                                        set: { on in
                                            if on { selected.insert(agent.id) } else { selected.remove(agent.id) }
                                        })
                                ).disabled(agent.conflict || agent.installed || installing).labelsHidden().toggleStyle(
                                    .switch
                                ).controlSize(.small)
                            }.padding(.vertical, 7)
                            Divider()
                        }
                    }.padding(.horizontal, 14).padding(.vertical, 4)
                }.frame(maxHeight: 236).background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 30).padding(.top, 16)
            } else if step == 2 {
                VStack(spacing: 16) {
                    Label(
                        tr("允许后可切换到对应桌面和窗口。", "Focus matching windows across desktops."),
                        systemImage: "checkmark.circle.fill")
                    Label(
                        tr("稍后再设置也可以，仍能查看会话状态。", "You can monitor sessions without this permission."),
                        systemImage: "info.circle")
                    Button(trusted ? tr("已允许", "Allowed") : tr("打开系统设置", "Open System Settings")) {
                        if let url = URL(
                            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                        {
                            NSWorkspace.shared.open(url)
                        }
                    }.disabled(trusted)
                }.font(.callout).padding(20).background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
                    .padding(24)
            } else if step == 3 {
                VStack(alignment: .leading, spacing: 17) {
                    Label(tr("悬停展开灵动岛", "Hover over the island"), systemImage: "cursorarrow")
                    Label(model.settings.switchKey.name + "  " + tr("切换会话", "Switch sessions"), systemImage: "keyboard")
                    Label(
                        tr("在设置中管理接入、用量和声音", "Manage integrations, usage and sounds in Settings"),
                        systemImage: "gearshape")
                }.font(.system(size: 13)).padding(.vertical, 25)
            }
            Spacer(minLength: 6)
            if !error.isEmpty {
                Text(error).font(.caption).foregroundStyle(.orange).lineLimit(3).padding(.horizontal, 26).padding(
                    .bottom, 5)
            }
            Button(action: advance) {
                Text(
                    installing
                        ? tr("正在连接…", "Connecting…")
                        : step == 3
                            ? tr("开始使用", "Get started")
                            : (step == 1 && !selected.isEmpty
                                ? tr("安装所选项并继续", "Install selected and continue") : tr("继续", "Continue"))
                )
                .font(.system(size: 14, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).disabled(installing || (step == 1 && loadingAgents))
            .padding(.horizontal, 34)
            HStack(spacing: 5) {
                ForEach(0..<4, id: \.self) { n in
                    Circle().fill(n == step ? Color.accentColor : Color.secondary.opacity(0.28)).frame(
                        width: 5, height: 5)
                }
            }.padding(.top, 16).padding(.bottom, 22)
        }.background(Color(nsColor: .windowBackgroundColor)).ignoresSafeArea()
            .onAppear {
                sample.animatesDemo = model.allowsMotion
                sample.settings.showBranch = false
                sample.geometry = .init(
                    screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32, desiredWidth: 648)
                scenes[0].seed(sample)
            }
            .task(id: agentRevision) {
                let agents = await model.appHookRows?() ?? []
                guard !Task.isCancelled else { return }
                detected = agents
                loadingAgents = false
            }
            .onChange(of: scene) { _, _ in scenes[scene].seed(sample) }
            .onReceive(Timer.publish(every: 3.2, on: .main, in: .common).autoconnect()) { _ in
                if step == 0 && sample.allowsMotion && !reduceMotion {
                    scene = (scene + 1) % scenes.count
                } else if step == 2 {
                    trusted = AXIsProcessTrusted()
                }
            }
    }
    private func advance() {
        if step == 3 {
            finish()
            return
        }
        if step == 1 && !selected.isEmpty {
            installing = true
            model.appHookSetup?(selected) { message in
                installing = false
                error = message ?? ""
                loadingAgents = true
                agentRevision &+= 1
                selected = []
                if message == nil { step += 1 }
            }
        } else {
            step += 1
        }
    }
}
