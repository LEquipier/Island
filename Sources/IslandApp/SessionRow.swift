import IslandCore
import SwiftUI

struct LimitedColumn<Content: View>: View {
    var maximum: CGFloat
    var minimum: CGFloat = 30
    var scrollID: String?
    var fillsHeight = false
    @ViewBuilder let content: () -> Content
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: !fillsHeight)
            }
            .scrollIndicators(.never, axes: .vertical)
            .scrollBounceBehavior(.basedOnSize)
            // The outer fixedSize asks the scroll view for its content height,
            // capped by the inner frame in the same layout pass.
            .frame(minHeight: fillsHeight ? maximum : min(minimum, maximum), maxHeight: maximum, alignment: .top)
            .fixedSize(horizontal: false, vertical: !fillsHeight)
            .onChange(of: scrollID, initial: true) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }
}

struct SessionRow: View, Equatable {
    let model: IslandModel
    let revision: UInt64
    let session: IslandSession
    let selectionTrack: Namespace.ID?

    // Moving the switcher highlight should only redraw the old and new selections.
    // Keep live rows (including editing and requests) on the full update path.
    private struct SwitcherInputs: Equatable {
        let settings: UInt64
        let width: CGFloat
        let now: Date
        let motion: Bool
    }
    private let passive: SwitcherInputs?

    init(model: IslandModel, revision: UInt64, session: IslandSession, selectionTrack: Namespace.ID? = nil) {
        self.model = model
        self.revision = revision
        self.session = session
        self.selectionTrack = selectionTrack
        if model.mode == .switcher, session.id != model.selectedID, !session.phase.interactive,
           model.editingName == nil, model.expandedDetail == nil {
            passive = SwitcherInputs(settings: model.settingsRevision, width: model.geometry.expandedWidth,
                                     now: model.now, motion: model.allowsMotion)
        } else {
            passive = nil
        }
    }

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.model === b.model && a.selectionTrack == b.selectionTrack && a.passive == b.passive
            && (a.passive != nil || a.revision == b.revision) && a.session == b.session
    }

    @State private var over = false
    @State private var expandedTasks = false
    @State private var expandedChildren = false
    @State private var allChildren = false
    @FocusState private var editing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var e: IslandEvent { session.current }
    private var size: CGFloat { model.settings.fontSize }
    private var selected: Bool { model.selectedID == session.id }
    private var disclosureAnimation: Animation? {
        reduceMotion || !model.allowsMotion ? nil : .smooth(duration: 0.19)
    }
    private var isSwitcher: Bool { model.mode == .switcher }
    private var isRequest: Bool { e.phase.interactive && (!isSwitcher || selected) }
    private var isExpanded: Bool { model.expandedDetail == session.id }
    private var contentInset: CGFloat { min(57, max(49, size * 4.25)) }
    private var elapsed: String {
        let minutes = max(0, Int(model.now.timeIntervalSince(session.created) / 60))
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 1440 { return "\(minutes / 60)h" }
        return "\(minutes/1440)d"
    }
    private var name: String {
        let name = session.title
        let project = e.projectName
        guard model.settings.projectName, !project.isEmpty, name.lowercased() != project.lowercased(),
            !name.hasPrefix(project + " · ")
        else { return name }
        return project + " · " + name
    }
    private var showPrompt: Bool {
        guard !isSwitcher else { return false }
        let prompt = e.prompt.oneLine
        return !prompt.isEmpty && session.title.caseInsensitiveCompare(prompt) != .orderedSame
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                header
                let allowed = session.pending.isEmpty
                Button {
                    model.archiveOnBoard(session.id)
                } label: {
                    Image(systemName: "archivebox")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(allowed ? (over ? 0.92 : 0.55) : 0.22))
                        .frame(width: 22, height: 20)
                        .background(.white.opacity(over && allowed ? 0.095 : 0), in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!allowed)
                .accessibilityLabel(tr("从 Island 看板归档", "Archive on Island only"))
                .accessibilityIdentifier("island.session.archive")
                .help(
                    allowed
                        ? tr("仅从 Island 看板收起，原会话不变", "Hide on Island only. The original session stays intact.")
                        : tr("请先处理待办请求", "Resolve pending requests first"))
            }
            if model.settings.showTasks, let tasks = e.metadata["tasks"], !isSwitcher { taskList(tasks) }
            if let goal = e.metadata["goal"]?.nonempty, !isSwitcher {
                GoalDetails(objective: goal, metadata: e.metadata, size: size)
            }
            if !isSwitcher { children }
            if isRequest && (selected || e.phase == .approval || e.requestID == nil) {
                InteractionCard(model: model, revision: revision, session: session).id(e.requestID ?? e.key)
            } else if isExpanded && !isSwitcher {
                CompletionCard(model: model, revision: revision, session: session)
            }
            if model.settings.showBackground && !isSwitcher, let tasks = model.tasks { tasks(e.key) }
        }
        .padding(.vertical, 6).padding(.horizontal, 6)
        .background {
            if selected && isSwitcher {
                let focus = RoundedRectangle(cornerRadius: 10, style: .continuous)
                let highlight = focus.fill(Color.sky.opacity(0.135))
                    .overlay(focus.strokeBorder(Color.sky.opacity(0.46)))
                if let selectionTrack, !reduceMotion && model.allowsMotion {
                    highlight.matchedGeometryEffect(id: "active-session", in: selectionTrack)
                } else {
                    highlight
                }
            } else {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.white.opacity(over ? 0.07 : 0))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(
                            .white.opacity(over ? 0.075 : 0))
                    )
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: over)
            }
        }
        .contextMenu { menu }
        .contentShape(Rectangle())
        .onHover { over = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.\(e.key)")
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 0) {
            PixelPet(phase: e.phase, tool: e.activityTool, provider: e.providerPet, animated: model.allowsMotion, scale: min(1.45, size / 9.2))
                .frame(width: contentInset, alignment: .leading)
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 5) {
                    if session.pinned {
                        Image(systemName: "pin.fill").font(.system(size: size - 1)).foregroundStyle(Color.tangerine)
                    }
                    if model.editingName == session.id {
                        TextField(
                            tr("会话名称", "Session name"),
                            text: Binding(get: { model.editText }, set: { model.editText = $0 })
                        )
                        .font(.system(size: size + 1.5, weight: .semibold))
                        .textFieldStyle(.plain)
                        .padding(3).background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
                        .onSubmit { model.commitName() }.focused($editing)
                        .onAppear { DispatchQueue.main.async { editing = true } }
                    } else {
                        let fullName = name
                        let title = session.title
                        ViewThatFits(in: .horizontal) {
                            if title != fullName { Text(fullName).fixedSize() }
                            Text(title)
                        }
                        .lineLimit(1).truncationMode(.tail)
                        .font(.system(size: size + 1.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.97))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(fullName)
                        .accessibilityLabel(fullName)
                    }
                    tags
                        .frame(maxWidth: tagLimit, alignment: .trailing)
                        .layoutPriority(0.8)
                    if session.unread {
                        // The unread target stays anchored even when the hover tools appear.
                        Button {
                            model.inspect(session)
                        } label: {
                            Circle().fill(e.phase.ink).frame(width: 6, height: 6)
                                .shadow(color: e.phase.ink.opacity(0.42), radius: 2.5)
                                .frame(width: 18, height: 17).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(tr("查看回复", "View reply"))
                            .accessibilityIdentifier("island.result.unread")
                    }
                }
                if showPrompt {
                    HStack(spacing: 4) {
                        Text(tr("你：", "You:")).foregroundStyle(.white.opacity(0.51)).fixedSize()
                        Text(e.prompt.oneLine).lineLimit(1).foregroundStyle(.white.opacity(0.78))
                    }.font(.system(size: size))
                }
                if model.settings.showDetail && (!e.phase.interactive || isSwitcher) { detail }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard model.editingName == nil else { return }
            model.select(session.id)
            if e.phase.interactive && e.requestID != nil && !isSwitcher { return }
            if model.settings.disableJump { model.inspect(session) } else { model.jump(e) }
        }
        .accessibilityAction(named: Text(tr("跳转", "Jump"))) { model.jump(e) }
    }

    private var tagLimit: CGFloat { max(135, min(360, (model.geometry.expandedWidth - contentInset - 40) * 0.48)) }
    private var tags: some View {
        let showActions = over && !isSwitcher && model.editingName == nil
        return ViewThatFits(in: .horizontal) {
            badges(full: true, includeHost: true).fixedSize()
            badges(full: false, includeHost: true).fixedSize()
            badges(full: false, includeHost: false)
        }
        .lineLimit(1)
        .frame(minWidth: 78, alignment: .trailing)
        .frame(height: max(16, size + 5))
        .opacity(showActions ? 0 : 1)
        .allowsHitTesting(!showActions)
        .accessibilityHidden(showActions)
        .overlay(alignment: .trailing) {
            if showActions { tools.transition(.opacity) }
        }
        .animation(reduceMotion || !model.allowsMotion ? nil : .easeOut(duration: 0.105), value: showActions)
    }
    private func badges(full: Bool, includeHost: Bool) -> some View {
        HStack(spacing: 4) {
            if let remote = e.metadata["remote"]?.nonempty {
                if full {
                    AgentBadge(text: remote, color: .tangerine, fontSize: size - 1.5).frame(maxWidth: 92)
                } else {
                    Image(systemName: "network").font(.system(size: size - 1)).foregroundStyle(Color.tangerine).help(
                        remote)
                }
            }
            if full, model.settings.showBranch, let branch = e.metadata["branch"]?.nonempty,
                !["main", "master", "HEAD"].contains(branch)
            {
                AgentBadge(text: branch, color: .white.opacity(0.63), fontSize: size - 1.5)
                    .frame(maxWidth: 90).help(branch)
            }
            AgentBadge(text: e.agentName, color: e.agentInk, fontSize: size - 1.5, icon: model.settings.showAgentIcon)
            if full && model.settings.showModel && !e.model.isEmpty {
                AgentBadge(text: e.model, fontSize: size - 1.5).frame(maxWidth: 104).help(e.model)
            }
            if full && model.settings.showEffort, let effort = e.metadata["effort"]?.nonempty {
                AgentBadge(text: effort, fontSize: size - 1.5)
            }
            if includeHost && !e.hostName.isEmpty {
                AgentBadge(
                    text: e.hostName, fontSize: size - 1.5, bundleID: e.metadata["hostBundleID"],
                    icon: model.settings.showHostIcon)
            }
            if !session.unread { AgentBadge(text: elapsed, color: .white.opacity(0.55), fontSize: size - 1.5) }
            if selected && !isSwitcher && full && (model.revealKeys || model.isDemo) {
                AgentBadge(text: model.settings.hint(.jump), color: .cyan.opacity(0.85), fontSize: size - 1.5)
            }
        }
    }
    private var tools: some View {
        HStack(spacing: 2) {
            RowTool(session.pinned ? "pin.slash" : "pin", session.pinned ? tr("取消置顶", "Unpin") : tr("置顶", "Pin")) {
                model.mutateBoard { $0.togglePin(session.id) }
            }
            if !e.phase.interactive && (!session.history.isEmpty || e.phase.finished) {
                RowTool(isExpanded ? "chevron.up" : "text.bubble", tr("查看完整回复", "Show full reply")) {
                    model.inspect(session)
                }
            } else if !e.cwd.isEmpty && e.metadata["remote"] == nil {
                RowTool("folder", tr("在访达中显示", "Show in Finder")) { model.fileAction?(e.cwd, e) }
            }
            RowTool("arrow.up.right", tr("前往会话", "Jump to session") + "  " + model.settings.hint(.jump)) {
                model.jump(e)
            }
        }
        .fixedSize()
    }

    private var detail: some View {
        HStack(spacing: 5) {
            if e.phase.active {
                let label =
                    e.tool.hasPrefix("mcp__") ? e.tool.components(separatedBy: "__").last?.nonempty : e.tool.nonempty
                Text(e.compactStatus ?? label ?? e.status).font(
                    .system(size: size - 0.3, weight: .medium, design: .monospaced)
                )
                .foregroundStyle(e.phase.ink).lineLimit(1).help(e.tool.nonempty ?? e.status)
                let description =
                    e.compactStatus == nil
                    ? (e.command.oneLine.nonempty ?? e.message.oneLine)
                    : e.metadata["compact"] == "end" ? tr("对话已压缩", "Context compacted") : elapsedLabel(e.timestamp)
                Text(description)
                    .foregroundStyle(.white.opacity(0.64)).lineLimit(1).truncationMode(.middle)
            } else if e.phase == .completed || e.phase == .failed {
                Button {
                    model.inspect(session)
                } label: {
                    HStack(spacing: 4) {
                        Text(e.message.oneLine.nonempty ?? e.status)
                            .lineLimit(1).truncationMode(.tail).foregroundStyle(
                                e.phase == .failed ? Color.rose : Color.secondaryInk)
                        if over { Image(systemName: isExpanded ? "chevron.up" : "chevron.down").font(.system(size: 8)) }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(tr("查看完整回复", "Show full reply"))
            } else {
                Text(e.message.oneLine.nonempty ?? e.status).lineLimit(1).foregroundStyle(e.phase.ink)
            }
            Spacer(minLength: 0)
            if let pc = e.metadata["contextPercent"].flatMap(Double.init), pc.isFinite, pc >= 0 && pc <= 100 {
                ContextMeter(percent: pc, size: size)
            }
            if model.settings.showOutputSpeed, let speed = e.metadata["outputSpeed"]?.nonempty {
                Text((e.metadata["outputSpeedSource"] == "elapsed" ? "≈ " : "") + speed + " t/s").font(
                    .system(size: size - 1, design: .monospaced)
                ).foregroundStyle(Color.tertiaryInk)
            }
        }.font(.system(size: size)).frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct TaskItem: Decodable {
        let title: String
        let status: String
    }
    @ViewBuilder private func taskList(_ json: String) -> some View {
        if let tasks = try? JSONDecoder().decode([TaskItem].self, from: Data(json.utf8)), !tasks.isEmpty {
            let complete = tasks.filter { ["completed", "done", "succeeded"].contains($0.status) }.count
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation(disclosureAnimation) { expandedTasks.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checklist")
                        Text(tr("任务", "Tasks")).fontWeight(.semibold)
                        Text("\(complete)/\(tasks.count)").monospacedDigit()
                        ProgressTrack(fraction: Double(complete) / Double(tasks.count), tint: .seafoam)
                            .frame(maxWidth: 90)
                        Image(systemName: "chevron.down").font(.system(size: 8))
                            .rotationEffect(.degrees(expandedTasks ? 180 : 0))
                    }
                }.buttonStyle(.plain)
                ForEach(Array(tasks.prefix(expandedTasks ? 128 : 3).enumerated()), id: \.offset) { _, item in
                    let done = ["completed", "done", "succeeded"].contains(item.status)
                    let active = ["running", "active", "in_progress"].contains(item.status)
                    Label(item.title, systemImage: done ? "checkmark.circle.fill" : active ? "circle.dotted" : "circle")
                        .foregroundStyle(done ? Color.seafoam : active ? Color.sky : Color.secondaryInk)
                        .lineLimit(2)
                }
                if !expandedTasks && tasks.count > 3 {
                    Button(tr("另有 \(tasks.count-3) 项", "\(tasks.count-3) more")) {
                        withAnimation(disclosureAnimation) { expandedTasks = true }
                    }.buttonStyle(
                        .plain)
                }
            }.padding(.leading, contentInset).font(.system(size: size - 0.3))
        }
    }
    private func elapsedLabel(_ stamp: Date) -> String {
        let span = max(0, Int(model.now.timeIntervalSince(stamp)))
        if span >= 3600 { return "\(span/3600)h \((span/60)%60)m" }
        if span >= 60 { return "\(span/60)m \(span%60)s" }
        return "\(span)s"
    }
    @ViewBuilder private var children: some View {
        let list = model.coordinator.board.children(of: session.id).filter { $0.foldedUnder(session) }
        if !list.isEmpty {
            let count = list.filter { $0.phase.active }.count
            let open = model.settings.showChildren != expandedChildren
            VStack(alignment: .leading, spacing: 7) {
                Button {
                    withAnimation(disclosureAnimation) { expandedChildren.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.branch").font(.system(size: size - 1))
                        Text(tr("子 Agent", "Subagents")).fontWeight(.semibold)
                        Text(
                            open
                                ? "(\(list.count))"
                                : tr(
                                    "\(count) 运行中 · \(list.count-count) 完成",
                                    "\(count) working · \(list.count-count) done")
                        )
                        .font(.system(size: size - 1, weight: .medium)).monospacedDigit()
                        Spacer()
                        if over { Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 8)) }
                    }.foregroundStyle(.white.opacity(0.48)).contentShape(Rectangle())
                }.buttonStyle(.plain)
                if open {
                    ForEach(list.prefix(allChildren ? list.count : 5)) { item in
                        let event = item.current
                        let nickname =
                            event.metadata["agentNickname"]?.nonempty ?? event.metadata["role"]?.nonempty ?? item.title
                        let activity =
                            event.tool.isEmpty ? event.message.oneLine : event.tool + "  " + event.command.oneLine
                        Button {
                            model.jump(event)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Circle().fill(event.phase.ink).frame(width: 6, height: 6)
                                    Text(nickname).fontWeight(.semibold).lineLimit(1).foregroundStyle(
                                        .white.opacity(0.73))
                                    Text(
                                        (event.phase.active
                                            ? (event.tool.isEmpty ? tr("处理中", "Working") : tr("执行工具", "Using tool"))
                                            : event.phase.action) + " · " + elapsedLabel(item.created)
                                    )
                                    .foregroundStyle(.white.opacity(0.54)).monospacedDigit().lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(event.agentName).font(.system(size: size - 0.5, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.36))
                                }
                                if !activity.isEmpty {
                                    HStack(spacing: 3) {
                                        Text("└").foregroundStyle(.white.opacity(0.24))
                                        Text(activity).fontWeight(.medium).lineLimit(1).foregroundStyle(
                                            .white.opacity(0.5))
                                    }.padding(.leading, 13)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if list.count > 5 {
                        Button(allChildren ? tr("收起", "Collapse") : tr("另有 \(list.count-5) 项", "\(list.count-5) more"))
                        { withAnimation(disclosureAnimation) { allChildren.toggle() } }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
            }.padding(8).background(.white.opacity(0.038), in: RoundedRectangle(cornerRadius: 6))
                .font(.system(size: size, weight: .medium))
        }
    }

    @ViewBuilder private var menu: some View {
        Button(tr("前往会话", "Jump to session")) { model.jump(e) }
        if model.canFollowUp?(e) == true {
            Button(tr("继续追问…", "Send follow-up…")) { model.followUp?(e) }
        }
        if !session.history.isEmpty {
            Button(tr("查看回复", "Show response")) { model.inspect(session) }
        }
        Button(session.pinned ? tr("取消置顶", "Unpin") : tr("置顶", "Pin")) {
            model.mutateBoard { $0.togglePin(session.id) }
        }
        Button(tr("重命名…", "Rename…")) { model.rename(session) }
        Button(tr("从 Island 看板归档", "Archive on Island only")) { model.archiveOnBoard(session.id) }.disabled(
            !session.pending.isEmpty)
        Divider()
        if !e.cwd.isEmpty {
            Button(tr("在访达中显示", "Show in Finder")) { model.fileAction?(e.cwd, e) }
            Button(tr("复制目录", "Copy directory")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(e.cwd, forType: .string)
            }
        }
        if !e.message.isEmpty {
            Button(tr("复制回复", "Copy response")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(e.message, forType: .string)
            }
        }
        if !e.cwd.isEmpty {
            Button(tr("隐藏此目录的会话", "Hide sessions in this directory")) { model.filter(session, field: .cwd) }
        }
        if !session.firstPrompt.isEmpty {
            Button(tr("屏蔽以此开头的提示词", "Filter prompts with this prefix")) { model.filter(session, field: .prompt) }
        }
    }
}

private struct ProgressTrack: View {
    let fraction: Double
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        Capsule().fill(.white.opacity(0.115))
            .overlay {
                Capsule().fill(tint)
                    .scaleEffect(x: fraction, y: 1, anchor: direction == .rightToLeft ? .trailing : .leading)
            }
            .frame(height: 4)
            .animation(reduce ? nil : .smooth(duration: 0.23), value: fraction)
            .accessibilityHidden(true)
    }
}

private struct GoalDetails: View {
    let objective: String
    let metadata: [String: String]
    let size: CGFloat
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    private var percent: Int? {
        guard let n = metadata["goalBudgetPercent"].flatMap(Int.init) else { return nil }
        return min(100, max(0, n))
    }
    private var status: (String, Color) {
        switch metadata["goalStatus"] {
        case "blocked": return (tr("已受阻", "Blocked"), .rose)
        case "paused": return (tr("已暂停", "Paused"), .tangerine)
        case "complete", "completed": return (tr("已完成", "Completed"), .seafoam)
        case "budget_limited": return (tr("预算受限", "Budget limited"), .tangerine)
        case "usage_limited": return (tr("用量受限", "Usage limited"), .tangerine)
        default: return (tr("进行中", "In progress"), .sky)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(reduce ? nil : .smooth(duration: 0.19)) { expanded.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "scope").foregroundStyle(status.1)
                    Text(objective).fontWeight(.medium).lineLimit(expanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                    Spacer()
                    AgentBadge(text: status.0, color: status.1, fontSize: size - 1)
                    Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if let percent {
                HStack {
                    Text(tr("已用预算", "Budget used")).foregroundStyle(.secondary)
                    ProgressTrack(fraction: Double(percent) / 100, tint: percent >= 90 ? .tangerine : .sky)
                    Text("\(percent)%").monospacedDigit().foregroundStyle(.secondary)
                }.font(.system(size: size - 1))
            }
            if expanded {
                HStack(spacing: 9) {
                    if let value = metadata["goalTokensUsed"] {
                        Text(value + (metadata["goalTokenBudget"].map { " / " + $0 } ?? "") + " tokens")
                    }
                    if let seconds = metadata["goalElapsed"].flatMap(Int.init), seconds >= 0 {
                        Text("\(seconds/60)m \(seconds%60)s")
                    }
                }.font(.system(size: size - 1, design: .monospaced)).foregroundStyle(Color.secondaryInk)
            }
        }
        .padding(8).background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        .font(.system(size: size))
    }
}

private struct RowTool: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    init(_ symbol: String, _ label: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                .frame(width: 23, height: 21)
                .foregroundStyle(Color.white.opacity(hovered ? 1 : 0.8))
                .background(.white.opacity(hovered ? 0.18 : 0.065), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
            .onHover { hovered = $0 }
            .animation(reduce ? nil : .easeOut(duration: 0.10), value: hovered)
    }
}
struct ContextMeter: View {
    let percent: Double
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        let color: Color = percent >= 95 ? .rose : percent >= 80 ? .tangerine : Color.white.opacity(0.62)
        HStack(spacing: 4) {
            ZStack {
                Circle().stroke(.white.opacity(0.14), lineWidth: 1.6)
                Circle().trim(from: 0, to: percent / 100).stroke(color, style: .init(lineWidth: 1.6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduce ? nil : .smooth(duration: 0.21), value: percent)
            }.frame(width: size - 2, height: size - 2)
            Text("\(Int(percent))%").monospacedDigit().font(.system(size: size - 1, weight: .medium)).foregroundStyle(
                color)
        }.fixedSize().accessibilityElement(children: .combine)
            .help(tr("上下文用量", "Context used"))
            .accessibilityLabel(tr("上下文用量", "Context used") + " \(Int(percent))%")
    }
}
