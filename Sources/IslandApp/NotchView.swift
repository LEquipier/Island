import IslandCore
import SwiftUI

private struct BodyMetrics: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct RevealAmount: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Report presentation progress without publishing a model change per frame.
private struct RevealProgress: AnimatableModifier {
    var amount: CGFloat
    let opening: Bool
    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }
    func body(content: Content) -> some View {
        content.allowsHitTesting(!opening || amount >= 0.985)
            .preference(key: RevealAmount.self, value: amount)
    }
}

/// The outgoing status must have disappeared before the full header becomes
/// legible. Tying both to spatial progress also makes reversals continuous.
struct NotchContentTransition: AnimatableModifier {
    enum Part { case compact, expanded }
    let part: Part
    var progress: CGFloat
    let ratio: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    static func opacity(for part: Part, progress: CGFloat) -> CGFloat {
        let bounds: (CGFloat, CGFloat) = part == .compact ? (0.51, 0.905) : (0.24, 0.815)
        let amount = min(1, max(0, (progress - bounds.0) / (bounds.1 - bounds.0)))
        return amount * amount * (3 - 2 * amount)
    }

    func body(content: Content) -> some View {
        let p = min(1, max(0, progress))
        let scale = part == .compact ? 1 - (1 - p) * 0.065 : ratio + (1 - ratio) * p
        content.opacity(Self.opacity(for: part, progress: p)).scaleEffect(scale, anchor: .top)
    }
    static func transition(_ part: Part, ratio: CGFloat) -> AnyTransition {
        .modifier(
            active: Self(part: part, progress: 0, ratio: ratio),
            identity: Self(part: part, progress: 1, ratio: ratio))
    }
}

enum ActionAnchor: Hashable {
    case viewport
    case control(KeyTarget, inEditor: Bool = false)
}
struct ActionBounds: PreferenceKey {
    static var defaultValue: [ActionAnchor: CGRect] { [:] }
    static func reduce(value: inout [ActionAnchor: CGRect], nextValue: () -> [ActionAnchor: CGRect]) {
        value.merge(nextValue()) { _, next in next }
    }
    static func visibleControls(_ bounds: [ActionAnchor: CGRect]) -> Set<KeyTarget> {
        guard let viewport = bounds[.viewport] else { return [] }
        let clipped = viewport.insetBy(dx: -0.5, dy: -0.5)
        return Set(
            bounds.compactMap { anchor, rect -> KeyTarget? in
                guard case .control(let key, _) = anchor, rect.height >= 16, rect.width > 8,
                    clipped.contains(rect)
                else { return nil }
                return key
            })
    }
}
extension View {
    func keyboardTarget(_ target: KeyTarget?, inEditor: Bool = false) -> some View {
        background(
            GeometryReader { geometry in
                if let target {
                    Color.clear.preference(
                        key: ActionBounds.self,
                        value: [.control(target, inEditor: inEditor): geometry.frame(in: .named("island.surface"))])
                }
            })
    }
}
/// The compact surface depends on a few values. Transcript content, elapsed
/// time and file changes must not invalidate the menu-bar view.
struct NotchView: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        NotchSurface(model: model, signature: SurfaceSignature(model)).equatable()
    }
}
struct SurfaceSignature: Equatable {
    let revision: UInt64
    let page: PanelMode
    let glance: UsageGlance?
    let detail: String?
    let revealAll: Bool
    let geometry: NotchGeometry
    let expanded, compact, quiet, usage, unread, glass, motion, demo: Bool
    let transparency, readability, fontSize: Double
    let language: String
    let phase: IslandPhase
    let tool: String
    let providerPet: ProviderPet
    let activityTool: String
    let signal: CompactSignal
    let count, attention: Int
    @MainActor init(_ m: IslandModel) {
        revision = m.mode.expanded ? m.panelRevision : 0
        page = m.mode
        glance = m.currentGlance
        detail = m.mode.expanded ? m.expandedDetail : nil
        revealAll = m.mode.expanded && m.showAll
        geometry = m.geometry
        expanded = m.mode.expanded
        compact = m.settings.compact
        quiet = m.quiet || m.muted
        usage = m.compactHasUsage
        unread = m.unread > 0
        glass = m.settings.glass
        transparency = m.settings.transparency
        readability = m.settings.readability
        fontSize = m.settings.fontSize
        language = m.settings.language
        motion = m.allowsMotion
        demo = m.isDemo
        count = m.activeCount
        attention = m.attentionCount
        phase = m.leadingTask?.phase ?? .idle
        tool = m.leadingTask?.current.status ?? ""
        providerPet = m.leadingTask?.current.providerPet ?? .island
        activityTool = m.leadingTask?.current.activityTool ?? ""
        signal = m.compactSignal
    }
}
private struct NotchSurface: View, Equatable {
    let model: IslandModel
    let signature: SurfaceSignature
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.model === b.model && a.signature == b.signature
    }
    @Environment(\.accessibilityReduceMotion) private var reduce
    private var g: NotchGeometry { model.geometry }
    private var expanded: Bool { signature.expanded }
    private var margin: CGFloat {
        if signature.glance != nil { return g.isNotched ? 8 : 0 }
        return expanded ? 16 : (g.isNotched ? 6 : 0)
    }
    private var outline: IslandContour {
        .init(attached: g.isNotched, shoulder: margin, radius: expanded ? (signature.glance == nil ? 21 : 14) : 12)
    }
    private var width: CGFloat { model.visibleIslandWidth }
    private var animation: Animation? {
        if !model.allowsMotion || reduce { return nil }
        return .spring(response: expanded ? 0.35 : 0.29, dampingFraction: expanded ? 0.91 : 0.96, blendDuration: 0.10)
    }
    var body: some View {
        let token = model.motionID
        let target = expanded
        let curve = animation
        let fit = min(1, g.compactWidth / max(1, width))
        VStack(spacing: 0) {
            if let glance = signature.glance {
                AlertWings(
                    item: glance, cutout: g.cutoutWidth, width: width, animated: model.allowsMotion,
                    showUsage: { model.expand(.usage) }, dismiss: { model.collapse() }
                )
                .id(glance.id)
                .frame(width: width, height: max(35, g.height))
                .transition(NotchContentTransition.transition(.expanded, ratio: fit))
            } else if expanded {
                ExpandedPanel(model: model, revision: signature.revision)
                    .frame(width: width)
                    .transition(NotchContentTransition.transition(.expanded, ratio: fit))
            } else {
                CompactPanel(model: model, signature: signature)
                    .frame(width: width, height: g.height)
                    .transition(NotchContentTransition.transition(.compact, ratio: 1))
            }
        }
        .frame(width: width)
        .coordinateSpace(name: "island.surface")
        .onPreferenceChange(ActionBounds.self) { bounds in
            model.registerControls(model.mode.expanded ? ActionBounds.visibleControls(bounds) : [])
        }
        .padding(.horizontal, margin)
        .background(
            IslandBackdrop(contour: outline, glass: signature.glass, expanded: expanded, settings: model.settings)
        )
        .overlay {
            if !expanded && model.allowsMotion && !reduce {
                CompactPulse(outline: outline, signal: signature.signal)
            }
        }
        .clipShape(outline)
        .contentShape(outline)
        .background(GeometryReader { proxy in Color.clear.preference(key: BodyMetrics.self, value: proxy.size.height) })
        .shadow(color: .black.opacity(expanded ? 0.37 : 0), radius: expanded ? 11 : 0, y: expanded ? 5 : 0)
        .onPreferenceChange(BodyMetrics.self) { h in
            if h > 0 { model.geometryChanged?(h) }
        }
        .padding(.top, g.topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .font(.system(size: model.settings.fontSize))
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .environment(\.colorScheme, .dark)
        .environment(\.locale, Locale(identifier: IslandText.language))
        .environment(\.layoutDirection, IslandText.language.hasPrefix("he") ? .rightToLeft : .leftToRight)
        .modifier(RevealProgress(amount: target ? 1 : 0, opening: target))
        .onPreferenceChange(RevealAmount.self) { amount in
            guard model.motionID == token else { return }
            model.expansionProgress?(amount)
            if target ? amount == 1 : amount == 0 {
                // End on a measured frame. Native views such as scroll indicators
                // can run their own animations after the silhouette is at rest.
                DispatchQueue.main.async { [weak model] in
                    model?.finishSurfaceMotion(expanded: target, generation: token)
                }
            }
        }
        .animation(curve, value: target)
        .animation(curve == nil ? nil : .smooth(duration: 0.235), value: signature.page)
        .animation(curve == nil ? nil : .smooth(duration: 0.21), value: signature.detail)
        .animation(curve == nil ? nil : .smooth(duration: 0.22), value: signature.revealAll)
        .animation(curve == nil ? nil : .smooth(duration: 0.20), value: signature.glance?.id)
    }
}

private struct CompactPanel: View {
    let model: IslandModel
    let signature: SurfaceSignature
    private var g: NotchGeometry { model.geometry }
    private var item: IslandSession? { model.leadingTask }
    @Environment(\.accessibilityReduceMotion) private var reduce
    private var phase: IslandPhase { signature.phase }
    private var attention: Bool { signature.attention > 0 }
    private var width: CGFloat { max(0, (g.compactWidth - g.cutoutWidth) * 0.5) }
    var body: some View {
        Button {
            model.expand()
        } label: {
            HStack(spacing: 0) {
                HStack(spacing: 4) {
                    PixelPet(phase: phase, tool: signature.activityTool, provider: signature.providerPet, animated: model.allowsMotion, scale: g.isNotched ? 1 : 0.85)
                        .frame(width: model.settings.compact ? 28 : 31)
                    if !model.settings.compact {
                        Text(item?.current.status ?? tr("等待中", "Idle"))
                            .font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
                            .contentTransition(.opacity)
                            .animation(
                                reduce || !model.allowsMotion ? nil : .easeInOut(duration: 0.15),
                                value: item?.current.status
                            )
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, model.settings.compact ? 7 : 11.5)
                .frame(width: width)
                Color.clear.frame(width: g.cutoutWidth)
                HStack(spacing: model.settings.compact && !model.compactHasUsage ? 2 : 4) {
                    Spacer(minLength: 0)
                    if model.compactHasUsage {
                        if model.header != nil { model.header?(true) } else if model.isDemo { DemoUsage(compact: true) }
                    }
                    if attention {
                        HStack(spacing: 4) {
                            Image(systemName: "bell.fill")
                            if !model.settings.compact {
                                Text(String(signature.attention)).fontWeight(
                                    .semibold)
                            }
                        }.font(.system(size: 9)).foregroundStyle(Color.tangerine)
                            .padding(.horizontal, model.settings.compact ? (signature.count >= 100 ? 0 : 2) : 7)
                            .padding(.vertical, 3.5).background(
                                Color.tangerine.opacity(0.17), in: Capsule()
                            )
                            .shadow(color: .tangerine.opacity(0.40), radius: 4)
                    } else if signature.unread {
                        Circle().fill(phase == .failed ? Color.rose : Color.seafoam).frame(width: 5, height: 5).shadow(
                            color: .seafoam, radius: 3)
                    } else if model.muted || model.quiet {
                        Image(systemName: "speaker.slash.fill").font(.system(size: 9)).foregroundStyle(
                            Color.secondaryInk)
                    }
                    Text(String(signature.count)).font(.system(size: 11, weight: .bold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.78).layoutPriority(1)
                        .contentTransition(.numericText(value: Double(signature.count)))
                        .animation(
                            reduce || !model.allowsMotion ? nil : .smooth(duration: 0.19), value: signature.count)
                    if !model.settings.compact && !model.compactHasUsage && !attention {
                        Text(model.activeCount == 1 ? tr("个会话", "session") : tr("个会话", "sessions"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.74))
                            .lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                .padding(.trailing, model.settings.compact ? (signature.count >= 100 ? 5 : 8) : 11.5)
                .frame(width: width)
            }
            .frame(height: g.height).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("island.compact")
        .accessibilityLabel(
            (item?.current.status ?? tr("等待中", "Idle")) + " · \(model.activeCount) " + tr("个会话", "sessions")
        )
        .contextMenu { QuickMenu(model: model) }
    }
}

private struct ExpandedPanel: View {
    let model: IslandModel
    let revision: UInt64
    @Namespace private var focus
    @Environment(\.accessibilityReduceMotion) private var reduce
    private var wing: CGFloat { max(0, (g.expandedWidth - g.cutoutWidth - 36) / 2) }
    private var g: NotchGeometry { model.geometry }
    private var bar: CGFloat { max(34, g.height) }
    private var limit: CGFloat { max(90, g.maximumHeight - bar - 17) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Group {
                    if model.mode == .usage || model.mode == .background || model.mode == .history {
                        Button {
                            model.expand()
                        } label: {
                            Label(tr("会话", "Sessions"), systemImage: "chevron.left").font(
                                .system(size: 11, weight: .medium))
                        }.buttonStyle(.plain)
                    } else if model.mode == .switcher {
                        Label(tr("切换会话", "Switch sessions"), systemImage: "arrow.up.arrow.down").font(
                            .system(size: 11, weight: .medium))
                    } else if model.headerHasUsage || model.isDemo {
                        Button {
                            if NSEvent.modifierFlags.contains(.option) {
                                model.cycleUsage?()
                            } else {
                                model.expand(.usage)
                            }
                        } label: {
                            if wing < 120 {
                                HStack(spacing: 5) {
                                    Image(systemName: "chart.bar.fill")
                                    Text(tr("用量", "Usage")).lineLimit(1)
                                }.font(.system(size: 11, weight: .medium))
                            } else if model.isDemo && model.header == nil {
                                ViewThatFits(in: .horizontal) {
                                    DemoUsage()
                                    DemoUsage(compact: true)
                                }
                            } else {
                                model.header?(false)
                            }
                        }
                        .buttonStyle(.plain)
                        .help(tr("查看用量，按住 ⌥ 点按以切换来源", "View usage. Option-click to switch source."))
                        .contextMenu {
                            Button(tr("切换来源", "Switch source")) { model.cycleUsage?() }
                            Button(tr("用量设置…", "Usage settings…")) { model.openSettings?(.usage) }
                        }
                    } else {
                        Button {
                            model.collapse()
                        } label: {
                            HStack(spacing: 5) {
                                PixelPet(phase: model.leadingTask?.phase ?? .idle, provider: model.leadingTask?.current.providerPet ?? .island, animated: false, scale: 0.72)
                                Text(tr("\(model.activeCount) 个会话", "\(model.activeCount) sessions")).font(
                                    .system(size: 10.5, weight: .medium))
                            }.foregroundStyle(.white.opacity(0.74))
                        }.buttonStyle(.plain)
                    }
                }
                .frame(width: wing, alignment: .leading)
                .clipped()
                Color.clear.frame(width: g.cutoutWidth)
                HStack(spacing: wing < 145 ? 3 : 8) {
                    Spacer(minLength: 0)
                    if wing >= (model.history.isEmpty ? 145 : 186) && model.settings.usageTab && model.headerHasUsage && model.mode != .usage {
                        HeaderIcon(name: "chart.bar.fill", help: tr("用量", "Usage")) { model.expand(.usage) }
                    }
                    if wing >= (model.history.isEmpty ? 110 : 155) && model.settings.showBackground && model.mode != .background && model.tasks != nil {
                        HeaderIcon(name: "terminal", help: tr("后台任务", "Background tasks")) { model.expand(.background) }
                    }
                    if model.mode.permitsNavigation && !model.history.isEmpty {
                        HeaderIcon(name: "clock.arrow.circlepath", help: tr("历史会话", "Session history")) {
                            model.expand(.history)
                        }
                    }
                    if model.mode.permitsNavigation && !model.coordinator.board.labels.archived.isEmpty {
                        Menu {
                            ForEach(model.archivedOnBoard, id: \.self) { id in
                                let title =
                                    model.coordinator.board.sessions[id]?.title ?? model.coordinator.board.labels.names[
                                        id] ?? id
                                Button {
                                    model.restoreOnBoard(id)
                                } label: {
                                    Label(
                                        tr("恢复", "Restore") + " · " + String(title.prefix(48)),
                                        systemImage: "arrow.uturn.backward")
                                }
                            }
                        } label: {
                            Image(systemName: "archivebox.fill").frame(width: 22, height: 22)
                        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .accessibilityLabel(tr("已归档", "Archived")).help(tr("已归档", "Archived"))
                    }
                    if model.pinsPanel || model.revealKeys {
                        HeaderIcon(name: model.pinsPanel ? "pin.fill" : "pin", help: tr("保持展开", "Keep open")) {
                            model.pinsPanel.toggle()
                        }
                    }
                    HeaderIcon(
                        name: model.muted || model.quiet ? "speaker.slash.fill" : "speaker.wave.2.fill",
                        help: tr("声音提醒", "Sounds")
                    ) { model.toggleMute() }
                    .contextMenu {
                        Button(tr("静音 30 分钟", "Mute for 30 minutes")) {
                            model.settings.mutedUntil = Date().addingTimeInterval(1800)
                        }
                        Button(tr("静音 1 小时", "Mute for 1 hour")) {
                            model.settings.mutedUntil = Date().addingTimeInterval(3600)
                        }
                        Button(tr("声音设置…", "Sound settings…")) { model.openSettings?(.sound) }
                    }
                    HeaderIcon(name: "gearshape.fill", help: tr("设置", "Settings")) { model.openSettings?(.general) }
                }.frame(width: wing, alignment: .trailing)
            }
            .padding(.horizontal, 18).frame(height: bar)
            .background(Color.black.opacity(0.001).contentShape(Rectangle()).onTapGesture { model.collapse() })
            .contextMenu { QuickMenu(model: model) }
            Group {
                switch model.mode {
                case .usage:
                    if let content = model.dashboard?() {
                        content.frame(height: min(390, limit)).padding(.horizontal, 14)
                    } else {
                        waiting
                    }
                case .notice:
                    if let notice = model.notice {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: notice.icon).font(.system(size: 19)).foregroundStyle(
                                notice.positive ? Color.seafoam : Color.tangerine)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(notice.title).font(.system(size: 13, weight: .semibold))
                                Text(notice.message).foregroundStyle(Color.secondaryInk).font(.system(size: 12))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            if let page = notice.destination {
                                Button(tr("设置…", "Settings…")) {
                                    if page == .extensions { model.showJumpSettings = true }
                                    model.collapse()
                                    model.openSettings?(page)
                                }.buttonStyle(IslandButtonStyle(height: 23, stretch: false))
                            }
                            HeaderIcon(name: "xmark", help: tr("关闭", "Close")) { model.collapse() }
                        }.padding(.horizontal, 20).padding(.vertical, 10)
                    }
                case .history:
                    LimitedColumn(maximum: limit, fillsHeight: model.history.count > 10) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(tr("历史会话", "Session history") + "  ·  " + String(model.history.count))
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.secondaryInk)
                            if model.history.isEmpty {
                                Text(tr("暂无历史会话", "No past sessions")).foregroundStyle(Color.secondaryInk)
                            }
                            ForEach(model.history) { item in
                                HStack(spacing: 10) {
                                    Circle().fill(item.phase.ink).frame(width: 6, height: 6)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title).lineLimit(1).truncationMode(.middle)
                                        Text(item.current.agentName + " · " + item.phase.action + " · "
                                             + item.lastActivity.formatted(date: .abbreviated, time: .shortened))
                                            .font(.system(size: 10)).foregroundStyle(Color.secondaryInk)
                                    }
                                    Spacer()
                                    Button(tr("恢复", "Restore")) { model.restoreOnBoard(item.id) }
                                        .buttonStyle(IslandButtonStyle(height: 23, stretch: false))
                                }.padding(.vertical, 4)
                            }
                        }.padding(.horizontal, 18)
                    }
                case .background:
                    LimitedColumn(maximum: limit) {
                        model.tasks?(nil).padding(.horizontal, 18)
                    }
                default:
                    if model.visible.isEmpty { waiting } else { list }
                }
            }
            .padding(.bottom, 12)
        }
        .background {
            let events = model.taskScope
            if !events.isEmpty { model.taskObserver?(events) }
        }
    }
    private var waiting: some View {
        VStack(spacing: 7) {
            PixelPet(phase: .idle, animated: false, scale: 1.6).padding(.bottom, 4)
            Text(tr("小岛等待中", "Waiting for an agent")).font(.system(size: 14, weight: .semibold))
            Text(model.errorStatus.nonempty ?? tr("重启终端或开启一个新会话", "Restart your terminal or start a new session."))
                .font(.system(size: 11)).foregroundStyle(Color.secondaryInk).lineLimit(3)
            if !model.history.isEmpty {
                Button(tr("历史会话", "Session history")) { model.expand(.history) }
                    .buttonStyle(IslandButtonStyle(height: 24, stretch: false)).padding(.top, 5)
            } else if let recent = model.archivedOnBoard.first {
                Button(tr("恢复最近归档", "Restore last archived session")) { model.restoreOnBoard(recent) }
                    .buttonStyle(IslandButtonStyle(height: 24, stretch: false)).padding(.top, 5)
            } else {
                Button(tr("配置 Agent", "Configure agents")) { model.openSettings?(.integrations) }
                    .buttonStyle(IslandButtonStyle(height: 24, stretch: false)).padding(.top, 5)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 17)
    }
    private var list: some View {
        let rows = model.rows
        // A row has at least 16 pt of badges, 12 pt of padding and 4 pt of spacing.
        // Once even that lower bound exceeds the viewport, skip fitting offscreen rows.
        let lazy = rows.count > 10 && CGFloat(rows.count) * 32 - 4 >= limit
        return LimitedColumn(maximum: limit, minimum: 44, scrollID: model.scrollID, fillsHeight: lazy) {
            Group {
                if lazy {
                    LazyVStack(spacing: 4) { rowContent(rows) }
                } else {
                    VStack(spacing: 4) { rowContent(rows) }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 5)
            .animation(
                model.mode == .switcher && model.allowsMotion && !reduce
                    ? .snappy(duration: 0.18, extraBounce: 0.02) : nil, value: model.selectedID)
        }.background(
            GeometryReader { view in
                Color.clear.preference(
                    key: ActionBounds.self, value: [.viewport: view.frame(in: .named("island.surface"))])
            })
    }

    @ViewBuilder private func rowContent(_ rows: [IslandSession]) -> some View {
        ForEach(rows) { session in
            SessionRow(model: model, revision: revision, session: session, selectionTrack: focus)
                .equatable().id(session.id)
        }
        if rows.count < model.visible.count && model.mode != .completion {
            Button(tr("显示全部 \(model.visible.count) 个会话", "Show all \(model.visible.count) sessions")) {
                model.showAll = true
            }
            .buttonStyle(IslandButtonStyle())
        }
        if model.mode == .switcher {
            HStack {
                Text(tr("↑ ↓ 选择　↩ 跳转　esc 收起", "↑ ↓ Select    ↩ Jump    esc Close"))
                Spacer()
                Text(
                    "\((model.visible.firstIndex(where:{ $0.id == model.selectedID }) ?? 0)+1) / \(model.visible.count)"
                )
            }.font(.system(size: 10.5)).foregroundStyle(Color.secondaryInk).padding(.horizontal, 6)
        }
    }
}

struct QuickMenu: View {
    @ObservedObject var model: IslandModel
    var body: some View {
        Button(tr("设置…", "Settings…")) { model.openSettings?(.general) }
        Button(tr("用量", "Usage")) { model.expand(.usage) }
        Button(model.muted ? tr("取消静音", "Unmute") : tr("静音", "Mute")) { model.toggleMute() }
        if !model.isDemo {
            Button(tr("回放演示", "Replay demo")) { model.presentGuide?() }
            Divider()
            Button(tr("退出 Island", "Quit Island")) { NSApp.terminate(nil) }
        }
    }
}
