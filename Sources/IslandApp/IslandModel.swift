import AppKit
import Carbon.HIToolbox
import Combine
import IslandCore
import SwiftUI

enum KeyTarget: Hashable {
    case decision(String)
    case feedback(String)
    case option(String, Int, Int)
    case submit(String, Int)
    var request: String {
        switch self {
        case .decision(let id), .feedback(let id), .option(let id, _, _), .submit(let id, _): return id
        }
    }
}

@MainActor final class IslandModel: ObservableObject {
    let defaults: UserDefaults
    let coordinator: SessionCoordinator
    private(set) var settingsRevision: UInt64 = 0
    @Published var settings: IslandSettings {
        didSet {
            if oldValue != settings {
                settingsRevision &+= 1
                if !snapshot && !isDemo { settings.save(in: defaults) }
                if oldValue.enabled != settings.enabled || oldValue.showIsland != settings.showIsland
                    || oldValue.nativeClaude != settings.nativeClaude || oldValue.codexPolicy != settings.codexPolicy
                    || oldValue.hostedApps != settings.hostedApps
                    || oldValue.desktopInteraction != settings.desktopInteraction
                    || oldValue.cursorPolicy != settings.cursorPolicy
                    || oldValue.claudeDesktop != settings.claudeDesktop
                {
                    releaseInactive()
                }
                if oldValue.filters != settings.filters || oldValue.silence != settings.silence
                    || oldValue.hostedApps != settings.hostedApps || oldValue.claudeDesktop != settings.claudeDesktop
                {
                    applyFilters()
                }
                if oldValue.unreadSeconds != settings.unreadSeconds || oldValue.readSeconds != settings.readSeconds
                    || oldValue.failureSeconds != settings.failureSeconds { refresh() }
                preferencesChanged?(oldValue)
            }
        }
    }
    @Published private(set) var visible: [IslandSession] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var mode: PanelMode = .collapsed
    @Published var notice: IslandNotice?
    @Published var geometry = NotchGeometry(
        screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32)
    @Published var hover = false
    @Published var revealKeys = false
    @Published var draft = QuestionDraft(questions: [])
    @Published var feedback = ""
    @Published var confirmingSession: String? {
        didSet { if oldValue != confirmingSession { keyTargetsChanged?() } }
    }
    @Published var editingName: String? {
        didSet {
            guard oldValue != editingName else { return }
            if editingName == nil && composingID == nil { keyboardFocus?(false) }
            keyTargetsChanged?()
        }
    }
    @Published var editText = ""
    @Published var scrollID: String?
    @Published var expandedDetail: String?
    @Published var pageIndex: [String: Int] = [:]
    @Published var demoScene: DemoScene?
    var isDemo: Bool { demoScene != nil }
    var animatesDemo = false
    var pendingReplay: (scene: DemoScene, generation: UInt64)?
    var allowsMotion: Bool { !snapshot || (isDemo && animatesDemo) }
    @Published var displayUsage = DisplayUsage()
    @Published var headerHasUsage = false
    @Published var compactHasUsage = false
    @Published var quiet = false
    @Published var errorStatus = ""
    @Published var installationWarning = ""
    @Published var selectedPage: SettingsPage = .general
    @Published var showJumpSettings = false
    @Published private(set) var compactSignal = CompactSignal()
    @Published var now = Date()
    private var lastTick = Date()
    @Published var showAll = false
    @Published var pinsPanel = false
    @Published var displayNames: [(String, String)] = []
    @Published var shortcutConflict = false
    @Published var reminder = ReminderPolicy()
    var preferencesChanged: ((IslandSettings) -> Void)?
    // The notch root observes this model once. Only the live branch receives a new
    // revision, so an outgoing list never rebuilds as a different page mid-fade.
    private var revisionSubscription: AnyCancellable?
    private(set) var panelRevision: UInt64 = 0
    private(set) var motionID: UInt64 = 0
    var prepareExpansion: (() -> Void)?
    var expansionProgress: ((CGFloat) -> Void)?
    var motionFinished: ((Bool, UInt64) -> Void)?
    var modeChanged: ((PanelMode) -> Void)?
    var geometryChanged: ((CGFloat) -> Void)?
    var openSettings: ((SettingsPage) -> Void)?
    var presentGuide: (() -> Void)?
    var followUp: ((IslandEvent) -> Void)?
    var canFollowUp: ((IslandEvent) -> Bool)?
    var webInfo: ((IslandEvent) -> WebRequestInfo?)?
    var openWeb: ((IslandEvent) -> Bool)?
    var webConfirmation: ((IslandEvent) -> IslandReply?)?
    var activityChanged: (() -> Void)?
    var jumpHandler: ((IslandEvent) -> Void)?
    var checkFrontmost: ((IslandEvent) async -> Bool)?
    var canSendToPhone: ((IslandEvent) -> Bool)?
    var onRead: ((String) -> Void)?
    var onDecision: ((IslandEvent) -> Void)?
    var onNotification: ((IslandEvent, Bool) -> Bool)?
    var appHookRows: (() async -> [GuideAgent])?
    var appHookSetup: ((Set<String>, @escaping (String?) -> Void) -> Void)?
    var unlinkAll: (() -> Void)?
    var changeDisplayUsage: ((DisplayUsage) -> Void)?
    var onActiveAgent: ((IslandEvent) -> Void)?
    var isAtSource: ((IslandEvent) -> Bool)?
    var cycleUsage: (() -> Void)?
    var header: ((Bool) -> AnyView)?
    var dashboard: (() -> AnyView)?
    var tasks: ((String?) -> AnyView)?
    var taskObserver: (([IslandEvent]) -> AnyView)?
    var taskScope: [IslandEvent] {
        // The preference controls inline rows only. The menu opens the
        // standalone task list even when inline discovery is switched off.
        guard settings.showBackground || mode == .background, !isDemo, taskObserver != nil else { return [] }
        switch mode {
        case .sessions, .attention, .background: return visible.map(\.current)
        case .completion: return [current?.current].compactMap { $0 }
        default: return []
        }
    }
    var fileAction: ((String, IslandEvent) -> Void)?
    var glanceSettings: (() -> AnyView)?
    var appSettings: ((SettingsPage) -> AnyView?)?
    var keyboardFocus: ((Bool) -> Void)?
    var exportDiagnostics: (() -> Void)?
    var changeLoginState: ((Bool) -> Void)?
    var startDemo: ((DemoScene) -> Void)?
    var visibleActions: Set<String>?
    private(set) var controlsOnScreen: Set<KeyTarget>?
    var surfaceReady = true {
        didSet { if oldValue != surfaceReady { keyTargetsChanged?() } }
    }
    func canUse(_ control: KeyTarget) -> Bool {
        guard surfaceReady, mode.expanded, visibleActions?.contains(control.request) != false else { return false }
        return controlsOnScreen?.contains(control) != false
    }
    func registerControls(_ targets: Set<KeyTarget>) {
        guard targets != controlsOnScreen else { return }
        controlsOnScreen = targets
        visibleActions = Set(targets.map(\.request))
        keyTargetsChanged?()
    }
    var keyTargetsChanged: (() -> Void)?
    func registerTargets(_ ids: Set<String>) {
        guard visibleActions != ids || controlsOnScreen != nil else { return }
        controlsOnScreen = nil
        visibleActions = ids
        keyTargetsChanged?()
    }
    private(set) var composingID: String?
    private var drafts = [String: (QuestionDraft, String)]()
    func replyFocus(_ id: String, focused: Bool) {
        let old = composingID
        if focused && currentRequestID == id {
            composingID = id
            dismissWork?.cancel()
            keyboardFocus?(true)
        } else if composingID == id {
            composingID = nil
        }
        if old != composingID {
            if composingID == nil && editingName == nil { keyboardFocus?(false) }
            keyTargetsChanged?()
        }
    }
    var currentRequestID: String?
    var snapshot = false
    var lastActivity = Date()
    private var dismissWork: DispatchWorkItem?
    private var noticeIsManual = false
    private var pendingGlances: [(UsageGlance, Date)] = []
    private var glanceWork: DispatchWorkItem?
    var currentGlance: UsageGlance? { mode == .notice ? notice?.glance : nil }
    var visibleIslandWidth: CGFloat {
        if !mode.expanded { return geometry.compactWidth }
        if currentGlance != nil {
            return min(geometry.expandedWidth, max(geometry.compactWidth, geometry.cutoutWidth + 310))
        }
        return geometry.expandedWidth
    }
    private var lastLabels: SessionLabels
    private var snoozes: [String: DispatchWorkItem] = [:]
    private var lastNotifications: [String: (IslandPhase, Date, String)] = [:]
    private(set) var heldOrder: [String]?
    private var lastAnswer = Date.distantPast
    var muted: Bool { settings.soundMuted || (settings.mutedUntil ?? .distantPast) > lastTick }
    var current: IslandSession? {
        if mode == .completion, let key = expandedDetail, selectedID == key { return coordinator.board.sessions[key] }
        return visible.first(where: { $0.id == selectedID }) ?? visible.first
    }
    @Published private(set) var history: [IslandSession] = []
    private(set) var activeCount = 0
    private(set) var leadingTask: IslandSession?
    private var nextExpiry = Date.distantFuture
    private var expiryWork: DispatchWorkItem?

    private func scheduleExpiry(_ deadline: Date) {
        guard deadline != nextExpiry else { return }
        nextExpiry = deadline
        expiryWork?.cancel()
        expiryWork = nil
        guard !snapshot, !isDemo, deadline != .distantFuture else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.nextExpiry == deadline else { return }
            self.nextExpiry = .distantFuture
            self.refresh()
        }
        expiryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: work)
    }
    private(set) var unread = 0
    private(set) var attentionCount = 0
    var hiddenIdle: Bool {
        !mode.expanded && !hover && settings.autoHide && lastTick.timeIntervalSince(lastActivity) >= 30
            && !visible.contains(where: { $0.phase.active || $0.current.isAttention || $0.unread })
    }
    var rows: [IslandSession] {
        if mode == .completion || mode == .notice { return [current].compactMap { $0 } }
        if showAll || mode == .switcher { return visible }
        return Array(visible.prefix(10))
    }
    init(defaults: UserDefaults = .standard, preview: Bool = false) {
        self.defaults = defaults
        self.settings = preview ? IslandSettings() : IslandSettings.load(from: defaults)
        var labels = SessionLabels()
        if !preview, let data = defaults.data(forKey: "SessionLabels"),
            let saved = try? JSONDecoder().decode(SessionLabels.self, from: data)
        {
            labels = saved
        }
        labels.trim(before: Date().addingTimeInterval(-30 * 86400))
        self.lastLabels = labels
        self.coordinator = SessionCoordinator(board: SessionBoard(labels: labels))
        self.snapshot = preview
        revisionSubscription = objectWillChange.sink { [weak self] _ in self?.panelRevision &+= 1 }
        applyFilters()
    }
    func mutateBoard(_ body: (inout SessionBoard) -> Void) {
        coordinator.configure(body)
        refresh()
    }
    func applyFilters() {
        mutateBoard { board in
            board.presets = settings.silence
            board.rules = settings.filters
            board.hiddenHosts = Set(settings.hostedApps.filter { $0.value == .hidden }.keys)
            if !settings.claudeDesktop { board.hiddenHosts.insert("com.anthropic.claudefordesktop") }
        }
    }
    func tick(_ date: Date) {
        lastTick = date
        if mode.expanded && mode != .usage && mode != .notice { now = date }
        if date >= nextExpiry { refresh() }
        if settings.cleanupHours > 0 {
            let cutoff = date.addingTimeInterval(-settings.cleanupHours * 3600)
            let expired = coordinator.board.sessions.compactMap { id, item -> String? in
                guard item.lastActivity < cutoff, !item.pinned, item.pending.isEmpty, !item.phase.active,
                      !item.current.isAttention, (coordinator.board.labels.retainedAt?[id] ?? .distantPast) < cutoff,
                      deadline(for: item) <= date || coordinator.board.labels.archived[id] != nil else { return nil }
                let expiry = deadline(for: item)
                // A long custom board duration must still leave a recovery window.
                if expiry != .distantFuture && expiry.timeIntervalSince(item.lastActivity) >= settings.cleanupHours * 3600
                    && expiry > cutoff { return nil }
                return id
            }
            if !expired.isEmpty { mutateBoard { board in for id in expired { board.forget(id) } } }
        }
        // Expiry and capacity eviction do not send an explicit SessionEnd.
        // Retain notification payloads only for the deduplication window.
        for (key, previous) in lastNotifications where date.timeIntervalSince(previous.1) >= 90
            || coordinator.board.sessions[key] == nil {
            lastNotifications.removeValue(forKey: key)
        }
        for key in snoozes.keys where coordinator.board.sessions[key] == nil {
            snoozes.removeValue(forKey: key)?.cancel()
        }
        if pageIndex.keys.contains(where: { coordinator.board.sessions[$0] == nil }) {
            pageIndex = pageIndex.filter { coordinator.board.sessions[$0.key] != nil }
        }
        if let until = settings.mutedUntil, until <= date { settings.mutedUntil = nil }
        if settings.kiroHint > 0,
            let stale = visible.first(where: {
                $0.phase.active && $0.current.agent == "kiro" && !$0.current.tool.isEmpty
                    && date.timeIntervalSince($0.lastActivity) > Double(settings.kiroHint)
            })
        {
            var e = stale.current
            e.phase = .waiting
            e.timestamp = date
            e.message = tr("可能需要你在 Kiro 中确认", "Kiro may be waiting for approval")
            receive(e)
        }
    }
    private func hiddenByArchivedParent(_ event: IslandEvent) -> Bool {
        guard !event.isAttention, let parent = event.parentKey else { return false }
        return coordinator.board.labels.archived[parent] != nil
    }

    private func deadline(for item: IslandSession) -> Date {
        guard !item.pinned, item.pending.isEmpty, !item.phase.active, !item.current.isAttention else {
            return .distantFuture
        }
        // Never tear down an active editor or the reply being read. The automatic
        // completion popover is not an explicit inspection and keeps its deadline.
        if editingName == item.id || (expandedDetail == item.id && (mode == .sessions || mode == .attention)) {
            return .distantFuture
        }
        let labels = coordinator.board.labels
        let retained = labels.retainedAt?[item.id]
        if item.phase == .idle && retained == nil { return .distantPast }
        let seconds: Int
        if item.phase == .failed && (item.unread || retained == nil) { seconds = settings.failureSeconds }
        else { seconds = item.unread ? settings.unreadSeconds : settings.readSeconds }
        guard seconds > 0 else { return .distantFuture }
        let start = retained ?? labels.unread[item.id] ?? item.lastActivity
        return start.addingTimeInterval(Double(seconds))
    }

    private func refresh() {
        var updated = coordinator.board.visible(holding: mode == .attention ? nil : heldOrder, liveBoard: true)
        if !coordinator.board.labels.archived.isEmpty {
            updated.removeAll { hiddenByArchivedParent($0.current) }
        }
        let reference = max(lastTick, Date())
        var past = [IslandSession]()
        var nearest = Date.distantFuture
        updated.removeAll { item in
            let expiry = deadline(for: item)
            if expiry <= reference {
                past.append(item)
                return true
            }
            nearest = min(nearest, expiry)
            return false
        }
        scheduleExpiry(nearest)
        if past.count > 1 { past.sort { $0.lastActivity > $1.lastActivity } }
        if history != past { history = past }
        if let detail = expandedDetail, mode == .sessions, !updated.contains(where: { $0.id == detail }) {
            expandedDetail = nil
        }
        if let key = editingName, !updated.contains(where: { $0.id == key }) {
            editingName = nil
            editText = ""
        }
        if mode == .completion {
            let result = expandedDetail.flatMap { coordinator.board.sessions[$0] }
            if let result, result.phase.finished, deadline(for: result) > reference, !coordinator.board.isFiltered(result),
                !hiddenByArchivedParent(result.current) {
                if selectedID != result.id { selectedID = result.id }
            } else {
                expandedDetail = nil
                if !hover && !pinsPanel {
                    collapse()
                    return
                }
                expand(.sessions)
            }
        }
        let oldIndex = mode == .switcher ? visible.firstIndex(where: { $0.id == selectedID }) : nil
        if updated != visible {
            var unreadCount = 0, attention = 0, working = 0
            var firstWaiting: IslandSession?, firstWorking: IslandSession?
            for entry in updated {
                if entry.unread { unreadCount += 1 }
                if entry.current.isAttention {
                    attention += 1
                    if firstWaiting == nil { firstWaiting = entry }
                } else if entry.phase.active {
                    working += 1
                    if firstWorking == nil { firstWorking = entry }
                }
            }
            unread = unreadCount
            activeCount = working + attention
            leadingTask = firstWaiting ?? firstWorking
            attentionCount = attention
            visible = updated
        } else if mode.expanded && mode != .usage && mode != .notice {
            // A child can change without changing its parent row.
            objectWillChange.send()
        }
        if mode != .completion
            && (!mode.expanded || selectedID == nil || !updated.contains(where: { $0.id == selectedID }))
        {
            let next: String?
            if let oldIndex, !updated.isEmpty {
                next = updated[min(oldIndex, updated.count - 1)].id
            } else {
                next = updated.first?.id
            }
            if selectedID != next {
                selectedID = next
                if mode.expanded { scrollID = next }
            }
        }
        syncDraft()
        if lastLabels != coordinator.board.labels {
            lastLabels = coordinator.board.labels
            if !snapshot && !isDemo, let data = try? JSONEncoder().encode(lastLabels) {
                defaults.set(data, forKey: "SessionLabels")
            }
        }
        activityChanged?()
        schedulePendingGlance()
    }
    private func syncDraft() {
        let event = current?.current
        let id = event?.requestID ?? (event?.phase == .question ? event?.key : nil)
        if currentRequestID != id || draft.questions != event?.questions ?? [] {
            if let previous = currentRequestID, !feedback.isEmpty || !draft.text.isEmpty || !draft.selected.isEmpty {
                drafts[previous] = (draft, feedback)
            }
            let live = Set(coordinator.board.sessions.values.flatMap { $0.pending.compactMap(\.requestID) })
            drafts = drafts.filter { live.contains($0.key) }
            let questions = event?.questions ?? []
            if let id, let stored = drafts.removeValue(forKey: id), stored.0.questions == questions {
                draft = stored.0
                feedback = stored.1
            } else {
                draft = QuestionDraft(questions: questions)
                if !feedback.isEmpty { feedback = "" }
            }
            currentRequestID = id
            if composingID != nil && editingName == nil { keyboardFocus?(false) }
            composingID = nil
            confirmingSession = nil
        } else if !drafts.isEmpty {
            let live = Set(coordinator.board.sessions.values.flatMap { $0.pending.compactMap(\.requestID) })
            drafts = drafts.filter { live.contains($0.key) }
        }
    }
    func releaseInactive() {
        coordinator.release { e in
            let p = policy(for: e)
            return !settings.enabled || (!settings.showIsland && canSendToPhone?(e) != true) || p == .hidden
                || p == .native || (p == .approvals && e.phase != .question)
                || (!settings.desktopInteraction && e.metadata["source"] == "desktop")
                || (!settings.claudeDesktop && e.metadata["hostBundleID"] == "com.anthropic.claudefordesktop")
        }
        refresh()
        if !settings.enabled || !settings.showIsland {
            clearPendingGlances()
            snoozes.values.forEach { $0.cancel() }
            snoozes.removeAll()
            if mode.expanded { collapse() }
        }
    }
    private func policy(for event: IslandEvent) -> HostedPolicy {
        if isDemo { return .off }
        let meta = event.metadata
        if let bundle = meta["hostBundleID"], let policy = settings.hostedApps[bundle], policy != .off { return policy }
        if event.agent == "claude", settings.nativeClaude && event.phase == .approval { return .approvals }
        if event.agent == "codex", event.phase == .approval {
            if settings.codexPolicy == "silent" || meta["autoReview"] == "true" { return .hidden }
            if settings.codexPolicy == "remind" { return .approvals }
        }
        if event.agent == "cursor", settings.cursorPolicy == "never" { return .approvals }
        return .off
    }
    func receive(_ raw: IslandEvent, reply: IslandResponder? = nil) {
        var event = raw
        let policy = policy(for: event)
        if policy == .hidden || !settings.enabled
            || (!settings.claudeDesktop
                && (event.agent == "claude-desktop"
                    || event.metadata["hostBundleID"] == "com.anthropic.claudefordesktop"))
        {
            reply?(.init(.passthrough))
            return
        }
        let useNative =
            (!settings.showIsland && canSendToPhone?(event) != true) || policy == .native
            || (policy == .approvals && event.phase != .question)
        if useNative { reply?(.init(.passthrough)) }
        if useNative && event.phase.interactive { event.metadata["jumpOnly"] = "true" }
        let wasPending = current?.current.requestID
        let before = coordinator.board.sessions[event.key]
        let session = coordinator.receive(event, reply: useNative ? nil : reply)
        if let session, let respondID = session.current.requestID, session.pending.count == 1, reply != nil {
            event.metadata["requestID"] = respondID
        }
        if event.phase.finished, pageIndex[event.key] != nil,
            event.phase == .ended || session?.history.last?.timestamp != before?.history.last?.timestamp
        {
            pageIndex.removeValue(forKey: event.key)
        }
        if event.phase == .ended {
            _ = onNotification?(event, true)
            snoozes.removeValue(forKey: event.key)?.cancel()
            lastNotifications.removeValue(forKey: event.key)
        }
        // Filtered housekeeping events must not wake an idle panel.
        if session != nil && (event.phase.active || event.isAttention || !event.initial) { lastActivity = Date() }
        refresh()
        if let old = wasPending,
            !coordinator.board.sessions.values.contains(where: { $0.pending.contains(where: { $0.requestID == old }) }),
            mode == .attention, !visible.contains(where: { $0.current.isAttention })
        {
            closeIfUnoccupied()
        }
        guard let item = session, !raw.initial, raw.timestamp >= (before?.lastActivity ?? .distantPast) || reply != nil
        else { return }
        if event.phase == .idle && item.phase.finished { return }
        if hiddenByArchivedParent(item.current) || deadline(for: item) <= max(lastTick, Date()) {
            snoozes.removeValue(forKey: item.id)?.cancel()
            _ = onNotification?(event, true)
            return
        }
        if !item.pending.isEmpty && reply == nil && (event.phase.active || event.phase == .idle) { return }
        if event.phase.active || event.phase == .idle {
            _ = onNotification?(event, muted || isDemo || snapshot)
            if before?.phase != event.phase { snoozes.removeValue(forKey: item.id)?.cancel() }
            if !mode.expanded && visible.first?.id == item.id { onActiveAgent?(event) }
            if mode == .completion && item.id == selectedID { closeIfUnoccupied() }
            return
        }
        guard event.phase.finished || event.isAttention else { return }
        let active = item.current
        if useNative && active.phase.interactive && (policy == .native || policy == .approvals)
            && !(event.agent == "codex" && settings.codexPolicy == "remind")
        {
            return
        }
        if event.phase.interactive && active.phase != event.phase { return }
        if let previous = lastNotifications[item.id], previous.0 == active.phase,
            before?.current.metadata["turnID"] == active.metadata["turnID"],
            before?.phase == active.phase, previous.2 == (active.requestID ?? active.message),
            Date().timeIntervalSince(previous.1) < 90
        {
            return
        }
        lastNotifications[item.id] = (active.phase, Date(), active.requestID ?? active.message)
        if event.parentKey != nil && !event.isAttention && !reminder.includeChildren { return }
        if active.metadata["goalStatus"] == "active" && active.phase == .completed { return }
        let atSource = settings.smartSuppression && isAtSource?(active) == true
        let silence = atSource || isDemo || snapshot
        let present = onNotification?(active, silence) ?? !silence
        if !silence && !quiet && !mode.expanded && settings.showIsland && !active.initial
            && active.metadata["silent"] != "true" && active.timestamp >= Date().addingTimeInterval(-120)
            && visible.contains(where: { $0.id == item.id })
            && ((active.isAttention && !settings.expandAttention) || (active.phase.finished && !reminder.completion))
        {
            compactSignal = CompactSignal(sequence: compactSignal.sequence &+ 1, phase: active.phase)
        }
        scheduleReminder(for: item)
        guard present, !quiet, !silence, settings.showIsland else { return }
        if active.isAttention {
            guard settings.expandAttention else { return }
            if mode == .switcher || editingName != nil
                || current?.current.requestID != nil && current?.id != item.id && mode.expanded
            {
                return
            }
            heldOrder = nil
            select(item.id)
            expand(.attention)
        } else if active.phase.finished && reminder.completion && (!mode.expanded || mode == .completion && !hover) {
            presentCompletion(item)
        }
    }
    private func presentCompletion(_ item: IslandSession) {
        guard item.phase.finished, !coordinator.board.isFiltered(item), !hiddenByArchivedParent(item.current) else { return }
        selectedID = item.id
        expandedDetail = item.id
        scrollID = item.id
        onActiveAgent?(item.current)
        expand(.completion)
        syncDraft()
        dismissLater(reminder.dwell)
    }
    private func scheduleReminder(for item: IslandSession) {
        snoozes.removeValue(forKey: item.id)?.cancel()
        guard !snapshot, !isDemo, reminder.delay > 0,
            item.current.isAttention ? reminder.attention : reminder.unread
        else { return }
        let task = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.snoozes.removeValue(forKey: item.id)
            Task { @MainActor in
                if self.settings.smartSuppression, await self.checkFrontmost?(item.current) == true { return }
                guard let s = self.coordinator.board.sessions[item.id], !self.coordinator.board.isFiltered(s),
                    !self.hiddenByArchivedParent(s.current), self.deadline(for: s) > Date(), s.phase == item.phase, s.current.requestID == item.current.requestID,
                    s.unread || s.current.isAttention, !self.quiet, self.settings.enabled
                else { return }
                if s.current.requestID == nil && s.lastActivity != item.lastActivity { return }
                var repeated = s.current
                repeated.metadata["reminder"] = "true"
                guard self.onNotification?(repeated, self.muted) != false, !self.mode.expanded,
                    self.settings.showIsland
                else { return }
                self.select(item.id)
                if s.current.isAttention && self.settings.expandAttention {
                    self.expand(.attention)
                } else if s.unread && self.reminder.completion {
                    self.presentCompletion(s)
                }
            }
        }
        snoozes[item.id] = task
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(reminder.delay), execute: task)
    }
    func cancelRequest(_ id: String) {
        guard coordinator.board.sessions.values.contains(where: { $0.pending.contains(where: { $0.requestID == id }) })
        else { return }
        coordinator.cancel(id)
        refresh()
        if mode == .attention && current?.pending.isEmpty != false {
            if let next = visible.first(where: { !$0.pending.isEmpty }) {
                select(next.id)
                scheduleReminder(for: next)
            } else {
                showNotice(
                    IslandNotice(
                        title: tr("请求已结束", "Request ended"),
                        message: tr("等待已结束，仍需处理时请返回原会话。", "If a decision is still needed, return to the session.")))
            }
        }
    }
    func openWebRequest(_ event: IslandEvent) -> Bool {
        guard event.isWebRequest, surfaceReady, mode.permitsNavigation,
            coordinator.board.sessions[event.key]?.pending.first == event,
            webInfo?(event)?.opened == false
        else { return false }
        let wasPinned = pinsPanel
        pinsPanel = true
        defer { if mode.expanded { pinsPanel = wasPinned } }
        guard openWeb?(event) == true, coordinator.board.sessions[event.key]?.pending.first == event else {
            return false
        }
        objectWillChange.send()
        return true
    }
    @discardableResult func finishWebRequest(_ event: IslandEvent) -> Bool {
        guard event.isWebRequest, surfaceReady, mode.permitsNavigation,
            coordinator.board.sessions[event.key]?.pending.first == event, webInfo?(event)?.opened == true,
            let reply = webConfirmation?(event), reply.action == .allow, !reply.text.isEmpty
        else { return false }
        return resolve(event, reply)
    }
    @discardableResult func answer(_ event: IslandEvent, _ reply: IslandReply) -> Bool {
        if event.isWebRequest || coordinator.board.sessions[event.key]?.pending.first?.isWebRequest == true {
            guard reply.action == .deny || reply.action == .passthrough else { return false }
        }
        return resolve(event, reply)
    }
    private func resolve(_ event: IslandEvent, _ reply: IslandReply) -> Bool {
        guard let token = event.requestID else { return false }
        guard coordinator.answer(sessionID: event.key, requestID: token, reply) else { return false }
        lastAnswer = Date()
        onDecision?(event)
        snoozes.removeValue(forKey: event.key)?.cancel()
        refresh()
        if let next = visible.first(where: { !$0.pending.isEmpty }) {
            select(next.id)
            scheduleReminder(for: next)
            if settings.showIsland && !quiet { expand(.attention) }
        } else if !pinsPanel && mode == .attention {
            if hover { expand(.sessions) } else { collapse() }
        }
        return true
    }
    func choose(_ index: Int, for event: IslandEvent) {
        guard event.requestID == currentRequestID, event.phase == .question else { return }
        if let reply = draft.choose(index) { answer(event, reply) }
    }
    func submit(for event: IslandEvent) {
        guard event.requestID == currentRequestID else { return }
        if let reply = draft.advance() { answer(event, reply) }
    }
    func jump(_ event: IslandEvent) {
        if isDemo {
            collapse()
            return
        }
        mutateBoard { $0.read(event.key) }
        snoozes.removeValue(forKey: event.key)?.cancel()
        if !pinsPanel { collapse() }
        jumpHandler?(event)
    }
    func select(_ id: String) {
        guard let i = visible.firstIndex(where: { $0.id == id }) else { return }
        if i >= 10 && mode != .switcher { showAll = true }
        if selectedID != id { selectedID = id }
        syncDraft()
        if let event = current?.current { onActiveAgent?(event) }
        scrollID = id
        keyTargetsChanged?()
    }
    func moveSelection(_ step: Int) {
        guard !visible.isEmpty else { return }
        let index = visible.firstIndex(where: { $0.id == selectedID }) ?? 0
        select(visible[(index + step + visible.count) % visible.count].id)
    }
    func inspect(_ session: IslandSession) {
        if mode == .completion {
            expandedDetail = nil
            expand(.sessions)
            mutateBoard { $0.read(session.id) }
            onRead?(session.id)
            if !visible.contains(where: { $0.id == session.id }), let parent = session.current.parentKey {
                select(parent)
            }
            return
        }
        select(session.id)
        if session.phase == .completed || session.phase == .failed || !session.history.isEmpty {
            let leavingSwitcher = mode == .switcher
            expandedDetail = expandedDetail == session.id && !leavingSwitcher ? nil : session.id
            mutateBoard { $0.read(session.id) }
            if leavingSwitcher { expand(.sessions) }
            onRead?(session.id)
        }
    }
    var archivedOnBoard: [String] {
        let records = coordinator.board.labels.archived
        return records.keys.sorted { (records[$0] ?? .distantPast) > (records[$1] ?? .distantPast) }
    }

    /// The label is local to this board. No jump, reply or host mutation.
    func archiveOnBoard(_ id: String) {
        guard let item = coordinator.board.sessions[id], item.pending.isEmpty else { return }
        snoozes.removeValue(forKey: id)?.cancel()
        if mode != .completion && expandedDetail == id { expandedDetail = nil }
        mutateBoard { $0.archive(id) }
        if mode == .attention && !visible.contains(where: { $0.current.isAttention }) { expand(.sessions) }
    }

    func restoreOnBoard(_ id: String) {
        let date = max(lastTick, Date())
        mutateBoard { $0.restore(id, at: date) }
        if mode == .history { expand(.sessions) }
        if mode.permitsNavigation && visible.contains(where: { $0.id == id }) { select(id) }
    }

    func rename(_ session: IslandSession) {
        editingName = session.id
        editText = session.title
        select(session.id)
        keyboardFocus?(true)
    }
    func commitName() {
        guard let editingName else { return }
        let name = editText
        self.editingName = nil
        mutateBoard { $0.rename(editingName, to: name) }
    }
    func filter(_ session: IslandSession, field: SessionFilter.Field) {
        let value = field == .cwd ? session.event.cwd : String(session.firstPrompt.oneLine.prefix(100))
        guard !value.isEmpty else { return }
        let filter = SessionFilter(value, field: field, match: field == .cwd ? .contains : .prefix)
        settings.filters.append(filter)
    }
    func expand(_ next: PanelMode = .sessions) {
        guard next.expanded else {
            collapse()
            return
        }
        if !mode.expanded {
            // Resize and lay out the still-folded view before publishing any expanded state.
            prepareExpansion?()
            motionID &+= 1
        }
        dismissWork?.cancel()
        if !mode.expanded && !snapshot { now = Date() }
        let releaseOrder = mode == .switcher && next != .switcher && !hover
        if next == .switcher && mode != .switcher {
            heldOrder = visible.map(\.id)
            if let first = visible.first { select(first.id) }
        } else if releaseOrder {
            heldOrder = nil
        }
        let closeDetail = next != .completion && next != .sessions && expandedDetail != nil
        if closeDetail { expandedDetail = nil }
        mode = next
        if releaseOrder || closeDetail { refresh() } else { syncDraft() }
        if next == .sessions, !showAll, visible.count > 10, let selectedID,
            !visible.prefix(10).contains(where: { $0.id == selectedID }) {
            showAll = true
            scrollID = selectedID
        }
        modeChanged?(next)
    }
    func collapse() {
        if mode.expanded { motionID &+= 1 }
        dismissWork?.cancel()
        editingName = nil
        composingID = nil
        confirmingSession = nil
        pinsPanel = false
        expandedDetail = nil
        revealKeys = false
        showAll = false
        scrollID = nil
        heldOrder = nil
        notice = nil
        mode = .collapsed
        refresh()
        selectedID = visible.first?.id
        syncDraft()
        modeChanged?(.collapsed)
    }
    private var availableForGlance: Bool {
        !mode.expanded && !hover && !pinsPanel && editingName == nil && composingID == nil
            && !visible.contains { $0.current.isAttention }
    }
    func clearPendingGlances() {
        glanceWork?.cancel()
        glanceWork = nil
        pendingGlances.removeAll()
    }
    func showGlance(_ item: UsageGlance, now: Date = Date()) {
        guard settings.enabled, settings.showIsland, !quiet, item.date.map({ $0 > now }) ?? true else { return }
        guard isDemo || availableForGlance else {
            // Keep alerts out of the way of active decisions and text input.
            pendingGlances.removeAll { $0.0.id == item.id || $0.1 <= now }
            pendingGlances.append((item, now.addingTimeInterval(90)))
            if pendingGlances.count > 6 { pendingGlances.removeFirst() }
            return
        }
        showNotice(.init(title: item.title, message: item.message, glance: item), duration: reminder.dwell)
    }
    private func schedulePendingGlance() {
        guard glanceWork == nil, !pendingGlances.isEmpty, availableForGlance else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.glanceWork = nil
            self.deliverPendingGlance()
        }
        glanceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: work)
    }
    func deliverPendingGlance(now: Date = Date()) {
        guard availableForGlance else { return }
        guard settings.enabled, settings.showIsland, !quiet else {
            clearPendingGlances()
            return
        }
        pendingGlances.removeAll { $0.1 <= now || ($0.0.date ?? .distantFuture) <= now }
        guard !pendingGlances.isEmpty else { return }
        showGlance(pendingGlances.removeFirst().0, now: now)
    }
    func showNotice(_ notice: IslandNotice, duration: Double = 5) {
        if mode.expanded && (editingName != nil || current?.current.requestID != nil) { return }
        noticeIsManual = duration == 0
        self.notice = notice
        expand(.notice)
        dismissLater(duration)
    }
    func closeIfUnoccupied() {
        if hover || pinsPanel { expand(.sessions) } else { collapse() }
    }
    func dismissLater(_ delay: TimeInterval) {
        dismissWork?.cancel()
        guard !snapshot, delay > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.hover && !self.pinsPanel && self.editingName == nil && self.composingID == nil else {
                return
            }
            self.collapse()
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    func hoverChanged(_ inside: Bool) {
        guard hover != inside else { return }
        hover = inside
        if settings.autoHide { lastActivity = Date() }
        keyTargetsChanged?()
        if inside {
            dismissWork?.cancel()
            if mode != .switcher { heldOrder = visible.map(\.id) }
        } else {
            if mode != .switcher {
                heldOrder = nil
                if mode == .sessions && (pinsPanel || !settings.autoCollapse) { refresh() }
            }
            schedulePendingGlance()
            if mode.expanded && mode != .switcher && !pinsPanel && editingName == nil && composingID == nil {
                if mode == .completion || mode == .notice {
                    if mode == .notice ? !noticeIsManual : reminder.dwell > 0 { dismissLater(0.8) }
                } else if settings.autoCollapse {
                    dismissLater(0.28)
                }
            }
        }
    }
    func toggleMute() {
        if muted {
            settings.mutedUntil = nil
            settings.soundMuted = false
        } else {
            settings.soundMuted = true
        }
    }
    func handleKey(code: Int, flags: NSEvent.ModifierFlags, repeated: Bool = false) -> Bool {
        guard settings.shortcuts && mode.expanded else { return false }
        if code == kVK_Escape {
            if confirmingSession != nil {
                confirmingSession = nil
                return true
            }
            if editingName != nil {
                editingName = nil
                editText = ""
                refresh()
            } else { collapse() }
            return true
        }
        if editingName != nil || confirmingSession != nil { return false }
        guard mode.permitsSessionKeys else { return false }
        if let composingID, let event = current?.current, event.requestID == composingID {
            // Respect the native editor, including IME composition, word navigation
            // and Ctrl-N/P. Only the explicit submit chord belongs to the panel.
            guard !repeated, code == settings.code(.submit),
                flags.intersection([.command, .control, .option, .shift]) == settings.panelFlags,
                canUse(event.phase == .plan ? .feedback(composingID) : .submit(composingID, draft.index))
            else { return false }
            if event.phase == .question {
                submit(for: event)
            } else if event.phase == .plan && !feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                answer(event, .init(.feedback, text: feedback))
            }
            return true
        }
        if mode == .switcher {
            let modifiers = flags.intersection([.control, .command, .option, .shift])
            if settings.reverseSwitcher, settings.switchShortcutActive,
                code == kVK_ANSI_Grave && modifiers == settings.switchKey.flags
                    || code == Int(settings.switchKey.key) && modifiers == settings.switchKey.flags.union(.shift)
            {
                moveSelection(-1)
                return true
            }
            if code == kVK_DownArrow || (code == kVK_ANSI_N && flags.contains(.control)) {
                moveSelection(1)
                return true
            }
            if code == kVK_UpArrow || (code == kVK_ANSI_P && flags.contains(.control)) {
                moveSelection(-1)
                return true
            }
            if code == kVK_Return, flags.intersection([.control, .option, .command, .shift]).isEmpty,
                let e = current?.current
            {
                jump(e)
                return true
            }
        }
        guard let e = current?.current,
            flags.intersection([.control, .command, .option, .shift]) == settings.panelFlags
        else { return false }
        if code == kVK_DownArrow {
            guard mode.permitsNavigation else { return false }
            moveSelection(1)
            return true
        }
        if code == kVK_UpArrow {
            guard mode.permitsNavigation else { return false }
            moveSelection(-1)
            return true
        }
        if code == settings.code(.jump) {
            jump(e)
            return true
        }
        guard !e.isWebRequest, !repeated, let requestID = e.requestID, Date().timeIntervalSince(lastAnswer) > 0.28,
            mode == .sessions || mode == .switcher || mode == .attention,
            visibleActions?.contains(e.requestID ?? "") != false,
            rows.contains(where: { $0.current.requestID == e.requestID })
        else { return false }
        if e.phase == .question {
            let keys = [
                kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8,
                kVK_ANSI_9,
            ]
            if let n = keys.firstIndex(of: code) {
                guard draft.question?.options.indices.contains(n) == true, canUse(.option(requestID, draft.index, n))
                else { return false }
                choose(n, for: e)
                return true
            }
            if code == settings.code(.submit) {
                guard canUse(.submit(requestID, draft.index)) else { return false }
                submit(for: e)
                return true
            }
        } else if e.phase.interactive {
            guard canUse(.decision(requestID)) else { return false }
            if code == settings.code(.similar) && e.metadata["allowSession"] == "true" {
                confirmingSession = e.requestID
                return true
            }
            if code == settings.code(.approve) && confirmingSession == nil {
                answer(e, .init(.allow))
                return true
            }
            if code == settings.code(.deny) {
                answer(e, .init(.deny))
                return true
            }
        }
        return false
    }
}

struct ReminderPolicy: Equatable {
    var attention = true, unread = true, completion = true, dismissOutside = false, includeChildren = false
    var delay: Int = 0
    var dwell: Double = 8
}

struct DisplayUsage: Equatable {
    var showCollapsed = false
    var showInMenu = false
    var dwell: Double = 5
    var dismissOutside = false
}

struct GuideAgent: Identifiable, Sendable {
    let id: String
    let name: String
    let canApprove: Bool
    let conflict: Bool
    let installed: Bool
}
