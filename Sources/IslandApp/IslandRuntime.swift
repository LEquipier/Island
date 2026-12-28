import SwiftUI
import AppKit
import Combine
import IslandCore
import IslandIntegrations
import IslandMonitor
import IslandUsage
import IslandRemote
import IslandCompanion
import ServiceManagement

@MainActor final class IslandRuntime: NSObject, NSApplicationDelegate {
    private(set) var model: IslandModel
    let config: RuntimeConfiguration
    let hooks: HookManager
    let automation: HookAutomation
    let bridge: IslandBridge
    let usage: UsageCenter
    let jump: SessionJumper
    let phone: CompanionCenter
    let followUps: SessionFollowUp
    private(set) lazy var remote: RemoteCenter = RemoteCenter(
        root: config.root, defaults: config.defaults, sink: sink, cancel: canceled,
        usage: { [weak self] e in
            DispatchQueue.main.async { self?.usage.ingestUsage(e) }
        })
    let namer = SessionNamer()
    private var monitor: SessionMonitor?
    private var desktop: DesktopRequestMonitor?
    private var subscriptions = Set<AnyCancellable>()
    private var timer: Timer?
    private var shutdown = false
    private var inFront = [String: Date]()
    private let pendingFocus = PendingDecisions()
    private var showHeadless: Bool { config.isSmoke || config.browserPreview }
    private let memory = IdleWatch()
    private(set) var windows: IslandWindows!
    private(set) var menu: MenuController!
    private(set) var panel: PanelController!
    private(set) var hookOK = false
    private(set) var ipcOK = false
    private var refreshDeferred = false
    private var nextIntegrationCheck = Date.distantPast
    private var checkingIntegrations = false
    private var installedState = IntegrationSnapshot([])
    init(_ options: RuntimeConfiguration) {
        self.config = options
        let defaults = options.defaults
        model = IslandModel(defaults: defaults, preview: options.browserPreview)
        hooks = HookManager(home: options.home, helperURL: options.helper, root: options.root)
        automation = HookAutomation(manager: hooks)
        bridge = IslandBridge(home: options.home, root: options.root)
        usage =
            options.browserPreview
            ? UsageCenter.preview() : UsageCenter(root: options.root, home: options.home, defaults: defaults)
        phone = CompanionCenter(root: options.root)
        followUps = SessionFollowUp(home: options.home, root: options.root)
        jump = SessionJumper(root: options.root, home: options.home)
        super.init()
        windows = IslandWindows(model: model)
        menu = MenuController(model)
        bind()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if config.browserPreview { return }
        if !config.isSmoke {
            NSApp.setActivationPolicy(.accessory)
            if let bundle = Bundle.main.bundleIdentifier {
                let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
                if let other = instances.first(where: {
                    $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                }) {
                    other.activate(options: [])
                    NSApp.terminate(nil)
                    return
                }
            }
        }
        start()
        if config.isSmoke { performProbe() }
    }
    func applicationWillTerminate(_ notification: Notification) { stop() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !showHeadless { windows.settings(.general) }
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private var sink: IslandSink {
        { [weak self] event, responder in
            DispatchQueue.main.async {
                guard let self, !self.shutdown else {
                    responder?(.init(.passthrough))
                    return
                }
                self.incoming(event, reply: responder)
            }
        }
    }
    private var canceled: @Sendable (String) -> Void {
        { [weak self] id in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingFocus.cancel(id)
                self.model.cancelRequest(id)
            }
        }
    }
    func start() {
        if !showHeadless { menu.start() }
        do {
            try hooks.prepareHelper()
            hookOK = true
        } catch { model.errorStatus = tr("命令行工具未就绪。", "Helper setup failed. ") + error.localizedDescription }
        do {
            try bridge.start(onEvent: sink, onCancel: canceled)
            ipcOK = true
        } catch {
            model.errorStatus = tr("无法监听本机会话。", "Could not listen for local events. ") + error.localizedDescription
        }
        if !showHeadless {
            phone.start()
            remote.start()
            automation.start()
            checkInstallations()
            model.settings.openAtLogin = SMAppService.mainApp.status == .enabled
        }
        if config.isSmoke {
            var prefs = usage.preferences
            prefs.soundsEnabled = false
            prefs.barkEnabled = false
            prefs.macBanners = false
            prefs.localCodexRefresh = false
            usage.preferences = prefs
        }
        usage.start()
        bindUsage()
        panel = PanelController(model, testing: showHeadless)
        panel.start()
        if !config.isSmoke || config.probeSessions { startMonitor() }
        if !showHeadless {
            timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.periodic() }
            }
            if let timer {
                timer.tolerance = 1
                RunLoop.main.add(timer, forMode: .common)
            }
            if model.settings.launchGuide {
                windows.tour()
            } else if CommandLine.arguments.contains("--settings") {
                windows.settings(.general)
            }
            if let i = CommandLine.arguments.firstIndex(of: "--demo"), i + 1 < CommandLine.arguments.count,
                let scene = DemoScene(rawValue: CommandLine.arguments[i + 1])
            {
                windows.preview(scene)
            }
        }
    }
    func stop() {
        guard !shutdown else { return }
        shutdown = true
        timer?.invalidate()
        subscriptions.removeAll()
        automation.stop()
        monitor?.stop()
        desktop?.stop()
        phone.stop()
        remote.stop()
        followUps.cancelAll()
        pendingFocus.stop()
        model.coordinator.finish()
        bridge.stop()
        usage.stop()
        panel?.stop()
        menu.stop()
        if let domain = config.probeDomain { config.defaults.removePersistentDomain(forName: domain) }
    }
    private func bind() {
        model.openSettings = { [weak self] in self?.windows.settings($0) }
        model.presentGuide = { [weak self] in self?.windows.tour() }
        model.startDemo = { [weak self] in self?.windows.preview($0) }
        model.exportDiagnostics = { [weak self] in if let self { LocalServices.export(model: self.model) } }
        model.changeLoginState = { [weak self] on in if let self { LocalServices.updateLogin(on, model: self.model) } }
        model.fileAction = { [weak self] path, e in
            guard let self, !self.showHeadless else { return }
            if path == e.cwd || e.metadata["remote"] != nil {
                LocalServices.reveal(path: path, event: e, model: self.model)
            } else {
                self.windows.previewFile(path, event: e)
            }
        }
        remote.onDisconnect = { [weak self] remoteID in
            guard let self else { return }
            let items = self.model.coordinator.board.sessions.values.filter {
                $0.current.metadata["remoteID"] == remoteID
            }
            for item in items {
                self.model.receive(
                    IslandEvent(
                        agent: item.current.agent, sessionID: item.current.sessionID, phase: .ended,
                        metadata: ["initial": "true"]))
            }
        }
        model.canFollowUp = { [weak self] e in
            guard let self, !self.showHeadless, !self.shutdown, self.model.settings.enabled else { return false }
            return self.followUps.availability(for: e) == nil
        }
        model.followUp = { [weak self] e in
            guard let self, self.model.canFollowUp?(e) == true else { return }
            self.model.collapse()
            self.windows.followUp(
                e,
                send: { [weak self] text in
                    guard let self else { throw FollowUpError.unavailable }
                    return try await self.send(text, to: e)
                }, cancel: { [weak self] in self?.followUps.cancel(e.key) })
        }
        model.webInfo = { [weak self] event in
            guard let self, !self.showHeadless, !self.shutdown,
                let status = self.followUps.webRequest(for: event)
            else { return nil }
            return WebRequestInfo(service: status.serverName, host: status.host, opened: status.opened)
        }
        model.openWeb = { [weak self] event in
            guard let self, !self.showHeadless, !self.shutdown, self.model.settings.enabled,
                let request = self.followUps.webRequest(for: event)
            else { return false }
            return self.followUps.openWebRequest(
                for: event,
                confirm: { url in
                    LocalServices.confirmBrowserLink(url, service: request.serverName, host: request.host)
                },
                open: { url in
                    guard !self.shutdown, self.model.settings.enabled,
                        self.model.coordinator.board.sessions[event.key]?.pending.first == event
                    else { return false }
                    return NSWorkspace.shared.open(url)
                })
        }
        model.webConfirmation = { [weak self] event in
            guard let self, !self.showHeadless, !self.shutdown, self.model.settings.enabled else { return nil }
            return self.followUps.webConfirmation(for: event)
        }
        phone.onReply = { [weak self] key, token, answer in
            guard let self, !self.shutdown, !self.showHeadless, self.model.settings.enabled,
                let e = self.model.visible.first(where: { $0.id == key })?.current, e.requestID == token,
                e.metadata["remote"] == nil, !e.isWebRequest
            else { return false }
            return self.model.answer(e, answer)
        }
        phone.canFollowUp = model.canFollowUp
        phone.onFollowUp = { [weak self] event, text in
            guard let self, !self.showHeadless else { throw FollowUpError.unavailable }
            return try await self.send(text, to: event)
        }
        model.jumpHandler = { [weak self] e in self?.jumpTo(e) }
        model.isAtSource = { [weak self] e in
            guard e.metadata["source"] != "followup", e.metadata["followUp"] != "true",
                let recorded = self?.inFront[e.key]
            else { return false }
            return -recorded.timeIntervalSinceNow < 2.0
        }
        model.onActiveAgent = { [weak self] e in
            self?.usage.setActiveAgent(e.agent, account: e.metadata["account"] ?? e.metadata["remote"] ?? "")
        }
        model.onDecision = { [weak self] event in self?.usage.withdraw(event.key) }
        model.checkFrontmost = { [weak self] event in
            guard let self, !self.shutdown, event.metadata["source"] != "followup" else { return false }
            return await self.jump.isFrontmost(event)
        }
        model.onRead = { [weak self] key in self?.usage.withdraw(key) }
        model.canSendToPhone = { [weak self] event in self?.phone.canHandle(event) ?? false }
        phone.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.shutdown, !self.model.settings.showIsland else { return }
                self.model.releaseInactive()
                self.model.applyFilters()
            }
        }.store(in: &subscriptions)
        model.onNotification = { [weak self] event, quiet in
            guard let self else { return false }
            self.usage.notify(event, muted: quiet || self.model.muted)
            return self.usage.shouldPresent(event, muted: quiet)
        }
        model.cycleUsage = { [weak self] in self?.usage.cycleProvider() }
        model.header = { [weak self] compact in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(UsageHeader(center: self.usage, compact: compact))
        }
        model.dashboard = { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(UsageDashboard(center: self.usage))
        }
        let taskFeed = BackgroundTaskFeed()
        model.taskObserver = { AnyView(taskFeed.observer(for: $0)) }
        model.tasks = { AnyView(BackgroundTasksView(feed: taskFeed, key: $0)) }
        model.appSettings = { [weak self] page in self?.page(page) }
        model.glanceSettings = { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(UsageGlanceSettingsView(center: self.usage))
        }
        model.changeDisplayUsage = { [weak self] values in
            guard let self else { return }
            var p = self.usage.preferences
            p.showMenuBar = values.showInMenu
            p.showCollapsed = values.showCollapsed
            p.dismissOnOutsideClick = values.dismissOutside
            p.dwellSeconds = values.dwell
            if values.showInMenu || values.showCollapsed { p.enabled = true }
            self.usage.preferences = p
        }
        model.activityChanged = { [weak self] in
            self?.panel?.activityChanged()
            self?.menu.refresh()
            if let self { self.phone.update(self.model.settings.enabled ? self.model.visible : []) }
        }
        model.preferencesChanged = { [weak self] old in self?.settingsChanged(old) }
        model.appHookRows = { [hooks] in
            await Task.detached(priority: .utility) {
                hooks.statuses().filter { $0.detected && !$0.manual && !$0.isEditor }.map {
                    GuideAgent(
                        id: $0.id, name: $0.name, canApprove: $0.canApprove,
                        conflict: $0.conflict, installed: $0.installed)
                }
            }.value
        }
        model.appHookSetup = { [weak self] choices, complete in
            self?.installSelected(choices, complete: complete)
        }
        model.unlinkAll = { [weak self] in self?.removeLocalIntegrations() }
        menu.selectProvider = { [weak self] key in self?.usage.selectProvider(key) }
        windows.setupDemo = { m in
            let example = UsageCenter.preview()
            example.preferences.showCollapsed = m.compactHasUsage
            m.header = { AnyView(UsageHeader(center: example, compact: $0)) }
            m.dashboard = { AnyView(UsageDashboard(center: example)) }
            m.cycleUsage = { example.cycleProvider() }
        }
    }
    private func installSelected(_ ids: Set<String>, complete: @escaping (String?) -> Void) {
        let manager = hooks
        Task {
            let result: [String] = await Task.detached(priority: .userInitiated) {
                let candidates = manager.statuses().filter { ids.contains($0.id) && !$0.conflict && !$0.installed }
                return candidates.compactMap { status in
                    do {
                        try manager.install(status.id)
                        return nil
                    } catch { return status.name + " · " + error.localizedDescription }
                }
            }.value
            nextIntegrationCheck = .distantPast
            checkInstallations()
            complete(result.joined(separator: "\n").nonempty)
        }
    }
    private func removeLocalIntegrations() {
        automation.stop()
        let manager = hooks
        Task {
            do {
                try await Task.detached {
                    try manager.setAutomatic(false)
                    try manager.removeAll()
                }.value
                model.errorStatus = tr("本地 Hook 已移除。", "Local hooks removed.")
            } catch { model.errorStatus = error.localizedDescription }
            if !shutdown { automation.start() }
        }
    }
    private func bindUsage() {
        usage.onSettings = { [weak self] in self?.windows.settings(.usage) }
        usage.onDisplaySettings = { [weak self] in self?.windows.settings(.display) }
        usage.onAlert = { [weak self] alert in
            guard let self, !self.showHeadless, self.model.settings.showIsland else { return }
            let source = self.usage.readings.first { $0.provider == alert.provider && $0.account == alert.account }
            guard let kind = UsageGlance.Kind(rawValue: alert.kind.rawValue) else { return }
            self.model.showGlance(
                .init(
                    id: alert.id, kind: kind,
                    provider: source?.name ?? UsageFormat.provider(alert.provider),
                    window: alert.windowLabel ?? "", value: alert.percent, cardCount: alert.cardCount,
                    date: alert.expiresAt, message: alert.message))
        }
        usage.objectWillChange.sink { [weak self] in
            guard let self, !self.refreshDeferred else { return }
            self.refreshDeferred = true
            DispatchQueue.main.async { [weak self] in
                self?.refreshDeferred = false
                self?.syncUsage()
            }
        }.store(in: &subscriptions)
        syncUsage()
    }
    func syncUsage() {
        let p = usage.preferences
        let header = p.enabled
        let collapsed = header && p.showCollapsed && usage.preferredReading != nil
        let changed = model.compactHasUsage != collapsed
        if model.headerHasUsage != header { model.headerHasUsage = header }
        if changed { model.compactHasUsage = collapsed }
        if usage.isQuiet != model.quiet { model.quiet = usage.isQuiet }
        if !p.enabled || usage.isQuiet {
            model.clearPendingGlances()
            if model.currentGlance != nil { model.collapse() }
        }
        let display = DisplayUsage(
            showCollapsed: p.showCollapsed, showInMenu: p.showMenuBar, dwell: p.dwellSeconds,
            dismissOutside: p.dismissOnOutsideClick)
        if model.displayUsage != display { model.displayUsage = display }
        let reminder = ReminderPolicy(
            attention: p.remindPending, unread: p.remindCompleted, completion: p.expandOnCompletion,
            dismissOutside: p.dismissOnOutsideClick, includeChildren: p.notifyChildren, delay: p.reminderSeconds,
            dwell: p.dwellSeconds)
        if model.reminder != reminder { model.reminder = reminder }
        if model.settings.expandAttention != p.expandOnAttention {
            model.settings.expandAttention = p.expandOnAttention
        }
        if changed { panel?.updatePlacement() }
        if !showHeadless { updateBadges() }
    }
    private func updateBadges() {
        let p = usage.preferences
        guard p.enabled && p.showMenuBar else {
            menu.showGlances([])
            return
        }
        let values: [UsageReading]
        if p.menuBarProviders.isEmpty {
            values = [usage.preferredReading].compactMap { $0 }
        } else {
            values = p.menuBarProviders.compactMap { name in
                usage.readings.first { $0.provider == name || $0.id == name }
            }
        }
        menu.showGlances(
            values.map {
                .init(id: $0.id, label: $0.name, value: usage.summary(for: $0))
            })
    }
    private func settingsChanged(_ old: IslandSettings) {
        if !showHeadless
            && (old.monitorLogs != model.settings.monitorLogs || old.lookback != model.settings.lookback
                || old.desktopInteraction != model.settings.desktopInteraction
                || old.claudeDesktop != model.settings.claudeDesktop || old.enabled != model.settings.enabled)
        {
            startMonitor()
        }
        if !model.settings.enabled { followUps.cancelAll() }
        if old.language != model.settings.language { model.objectWillChange.send() }
        if old.monitorLogs && !model.settings.monitorLogs {
            // Keep live callback-backed sessions and discard passive snapshots.
            let passive = model.coordinator.board.sessions.values.filter {
                $0.pending.isEmpty && ["log", "process", "desktop"].contains($0.event.metadata["source"] ?? "")
            }
            model.mutateBoard { board in
                for item in passive { board.forget(item.id) }
            }
        }
        if !model.settings.showIsland || !model.settings.enabled { pendingFocus.stop() }
        let s = model.settings
        if s.compact != old.compact || s.width != old.width || s.height != old.height
            || s.customNotchWidth != old.customNotchWidth || s.customNotchHeight != old.customNotchHeight
            || s.screen != old.screen || s.hideFullScreen != old.hideFullScreen || s.dynamicFusion != old.dynamicFusion
            || s.enabled != old.enabled || s.showIsland != old.showIsland || s.autoHide != old.autoHide
        {
            panel?.updatePlacement()
        } else {
            panel?.activityChanged()
            model.keyTargetsChanged?()
        }
        menu.refresh()
    }
    private func startMonitor() {
        monitor?.stop()
        desktop?.stop()
        guard model.settings.monitorLogs && model.settings.enabled else { return }
        if model.settings.desktopInteraction && !showHeadless {
            let observer = DesktopRequestMonitor(
                sink: sink,
                fallback: { [weak self] event in
                    DispatchQueue.main.async {
                        self?.model.showNotice(
                            .init(title: tr("请回原会话确认", "Review in the original app"), message: event.hostName))
                    }
                })
            desktop = observer
            observer.start()
        } else {
            desktop = nil
        }
        let duration = model.settings.lookback
        var options = SessionMonitorOptions(lookback: duration, additionalHomes: installedState.roots)
        options.includeClaudeDesktop = model.settings.claudeDesktop
        let scan = SessionMonitor(home: config.home, root: config.root, options: options)
        monitor = scan
        let target = sink
        let observer = desktop
        scan.start { event, cb in
            observer?.observe(event)
            target(event, cb)
        }
    }

    private func checkInstallations() {
        guard !showHeadless, !checkingIntegrations, Date() >= nextIntegrationCheck, model.settings.enabled else {
            return
        }
        let manager = hooks
        checkingIntegrations = true
        nextIntegrationCheck = Date().addingTimeInterval(90)
        Task {
            let snapshot = await Task.detached(priority: .utility) { IntegrationSnapshot(manager.statuses()) }.value
            checkingIntegrations = false
            guard !shutdown else { return }
            let newlyMissing = snapshot.missing.subtracting(installedState.missing)
            let changed = installedState.roots != snapshot.roots
            installedState = snapshot
            if changed { startMonitor() }
            if !newlyMissing.isEmpty {
                let info = newlyMissing.sorted().joined(separator: ", ")
                usage.postSystemBanner(
                    id: "island.missing-hooks", title: "Island · " + tr("集成", "Integrations"),
                    message: info + " · " + tr("已移除的 Hook", "Removed hooks"))
                model.installationWarning = info
            } else if snapshot.missing.isEmpty {
                model.installationWarning = ""
            }
        }
    }
    private func periodic() {
        let now = Date()
        for (id, recorded) in inFront where now.timeIntervalSince(recorded) >= 2 {
            inFront.removeValue(forKey: id)
        }
        model.tick(now)
        checkInstallations()
        panel?.maintenance()
        if model.displayUsage.showInMenu { updateBadges() }
        memory.check(model)
    }
    private func incoming(_ event: IslandEvent, reply: IslandResponder?) {
        pendingFocus.invalidate(for: event)
        let isFollowUp = event.metadata["source"] == "followup" || event.metadata["followUp"] == "true"
        if !isFollowUp, event.metadata["source"] == "log", !model.settings.monitorLogs {
            reply?(.init(.passthrough))
            return
        }
        let shouldCheck =
            !isFollowUp && !config.isSmoke && model.settings.smartSuppression && !event.initial
            && (event.isAttention || event.phase == .completed || event.phase == .failed)
        if !shouldCheck {
            apply(event, reply)
            return
        }
        let flag = pendingFocus.begin(event, reply: reply)
        Task {
            let focused = await jump.isFrontmost(event)
            guard pendingFocus.claim(flag), !shutdown else { return }
            if focused { inFront[event.key] = Date() } else { inFront.removeValue(forKey: event.key) }
            if let last = model.coordinator.board.sessions[event.key],
                last.lastActivity > event.timestamp && last.phase.finished
            {
                reply?(.init(.passthrough))
                return
            }
            if focused && reply != nil && event.metadata["source"] != "desktop" && !phone.canHandle(event) {
                reply?(.init(.passthrough))
                model.receive(event)
            } else {
                apply(event, reply)
            }
        }
    }
    private func apply(_ event: IslandEvent, _ responder: IslandResponder?) {
        model.receive(event, reply: responder)
        if model.settings.aiNaming && !showHeadless && event.agent == "claude", event.phase == .completed,
            !event.initial && model.coordinator.board.labels.names[event.key] == nil,
            let s = model.visible.first(where: { $0.id == event.key })
        {
            Task {
                if let title = await namer.suggest(s.event), model.settings.aiNaming,
                    model.coordinator.board.labels.names[event.key] == nil,
                    model.coordinator.board.sessions[event.key]?.lastActivity == s.lastActivity
                {
                    model.mutateBoard { $0.rename(event.key, to: title) }
                }
            }
        }
    }
    private func send(_ text: String, to event: IslandEvent) async throws -> String {
        guard !showHeadless, !shutdown, model.settings.enabled,
            model.visible.first(where: { $0.id == event.key })?.current == event
        else { throw FollowUpError.expired }
        return try await followUps.send(text, to: event, confirmed: true, onEvent: sink, onCancel: canceled)
    }
    private func jumpTo(_ e: IslandEvent) {
        guard !showHeadless else { return }
        usage.withdraw(e.key)
        Task {
            let result = await jump.jump(e, preferCodexApp: model.settings.codexAppJump)
            guard !shutdown, !result.exact, !result.message.isEmpty, !model.mode.expanded,
                !["session-link", "editor", "custom"].contains(result.route)
            else { return }
            let page: SettingsPage? =
                switch result.route {
                case "editor-activate": .integrations
                case "kitty-activate", "warp-activate": .extensions
                default: nil
                }
            if !result.success || page != nil || result.route == "rex-activate" {
                model.showNotice(
                    .init(
                        title: result.success
                            ? tr("已切换应用", "Switched to app") : tr("无法定位原会话", "Could not locate this session"),
                        message: result.message,
                        icon: result.success ? "info.circle.fill" : "exclamationmark.triangle.fill",
                        destination: page))
            }
        }
    }
    func page(_ selection: SettingsPage) -> AnyView? {
        switch selection {
        case .integrations:
            return AnyView(
                IntegrationSettingsView(
                    manager: hooks,
                    hostedApps: { [weak model] in
                        guard let model else { return AnyView(EmptyView()) }
                        return AnyView(HostedSettings(model: model))
                    }))
        case .usage: return AnyView(UsageSettingsView(center: usage))
        case .notifications:
            return AnyView(
                VStack(spacing: 21) {
                    NotificationSettingsView(center: usage)
                    SettingsGroup(tr("会话过滤", "Filters")) {
                        PreferenceRow(tr("管理预设和自定义过滤", "Manage session filters")) {
                            Button(tr("打开…", "Open…")) { [weak self] in self?.model.selectedPage = .filters }
                        }
                    }
                })
        case .ssh: return AnyView(RemoteSettingsView(center: remote))
        case .companion: return AnyView(CompanionSettingsView(center: phone))
        case .sound: return AnyView(SoundSettingsView(center: usage))
        case .extensions: return AnyView(ExtensionSettings(model: model))
        default: return nil
        }
    }
    private func performProbe() {
        Task {
            let duration = Double(ProcessInfo.processInfo.environment["ISLAND_PROBE_SECONDS"] ?? "") ?? 1.5
            try? await Task.sleep(for: .seconds(max(1, min(180, duration))))
            let initial = model.visible.count
            let pass = ipcOK && hookOK && panel.panel.frame.width > 0 && bridge.socketURL.isFileURL
            print(
                "Island probe: IPC=\(ipcOK) helper=\(hookOK) panels=\(panel.panel.frame.width) initialSessions=\(initial) readings=\(usage.readings.count) pendingIndex=\(usage.filesPending)"
            )
            if !pass { fputs("Island probe failed: \(model.errorStatus)\n", stderr) }
            stop()
            exit(pass ? 0 : 1)
        }
    }
}

struct RuntimeConfiguration {
    let root: URL
    let home: URL
    let helper: URL
    let defaults: UserDefaults
    let isSmoke: Bool
    let browserPreview: Bool
    let probeSessions: Bool
    let probeDomain: String?
    init(smoke: Bool = false, preview: Bool = false, sessions: Bool = false) {
        isSmoke = smoke
        browserPreview = preview
        probeSessions = sessions
        root = IslandPaths.root
        let sandbox = ProcessInfo.processInfo.environment["ISLAND_HOME"] != nil
        home =
            sandbox && !sessions
            ? root.appendingPathComponent("config-home") : FileManager.default.homeDirectoryForCurrentUser
        probeDomain = smoke ? "local.island.probe." + UUID().uuidString : nil
        if sandbox {
            let name = probeDomain ?? ("local.island.sandbox." + root.lastPathComponent)
            defaults = UserDefaults(suiteName: name) ?? UserDefaults.standard
        } else {
            defaults = UserDefaults.standard
        }
        let embedded = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/island")
        helper =
            FileManager.default.isExecutableFile(atPath: embedded.path)
            ? embedded
            : URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent(
                "IslandBridgeCLI")
    }
}
