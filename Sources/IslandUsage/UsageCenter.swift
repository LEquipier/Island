import Foundation
import AppKit
import SwiftUI
import IslandCore

@MainActor public final class UsageCenter: ObservableObject {
    @Published public var preferences: UsagePreferences {
        didSet {
            guard preferences != oldValue else { return }
            if !isPreview { preferences.persist(in: defaults) }
            if running { applyChanges(from: oldValue) }
        }
    }
    @Published public private(set) var readings: [UsageReading] = []
    @Published public private(set) var buckets: [UsageBucket] = [] {
        didSet { bucketRevision &+= 1 }
    }
    private(set) var bucketRevision: UInt64 = 0
    @Published public private(set) var isQuiet = false
    @Published public private(set) var isAway = false
    @Published public private(set) var isRefreshing = false
    @Published public private(set) var filesPending = 0
    @Published public private(set) var unreadable = 0
    @Published public private(set) var activeAgent = ""
    @Published public private(set) var activeAccount = ""
    @Published public private(set) var barkStatus = ""
    @Published public private(set) var errorText = ""
    @Published var lastError: [String: UsageFailure] = [:]
    @Published var networkBusy: Set<String> = []
    @Published var codexStatus = ""
    @Published var codexRefreshError: String?
    @Published var codexSnapshot: CodexQuota.Snapshot?
    @Published var soundRevision = 0
    @Published private var selected: String?

    public var externalQuiet = false {
        didSet { if externalQuiet != oldValue { updateEnvironment() } }
    }
    public var onAlert: ((UsageAlert) -> Void)?
    public var onSettings: (() -> Void)?
    public var onDisplaySettings: (() -> Void)?
    public let root: URL
    public let home: URL
    let files: UsageFiles
    let defaults: UserDefaults
    let vault: UsageVault
    let library: SoundLibrary
    let audio: SoundPlayer
    let environment = NotificationEnvironment()
    var isPreview = false
    private let index: UsageIndex
    private var lock: Int32?
    private(set) var running = false
    private var startedAt = Date.distantFuture
    private var timer: Task<Void, Never>?
    private var scan: Task<Void, Never>?
    private var forceNextScan = false
    private var nextScan = Date.distantPast
    private var pending: [UsageAlert] = []
    private var nextAlert = Date.distantPast
    private(set) var quotaPace = QuotaPace()
    private var alertBook = UsageAlertBook()
    private var gate = SessionNotificationGate()
    private var lastReadings: [String: UsageReading] = [:]
    private var desktopReadings: [UsageReading] = []
    @Published private(set) var refreshingCards: Set<String> = []
    @Published private(set) var cardResults: [String: CardResult] = [:]
    private var batchTasks: [String: Task<Void, Never>] = [:]
    private var feedbackTasks: [String: Task<Void, Never>] = [:]
    @Published private(set) var cardAccounts = QuotaAccounts()
    private var directoryKey: [String] = []
    private var directoryTime = Date.distantPast
    private var directoryVersion = 0
    private var accountNumbers: [String: Int] = [:]
    private var mobileSessions: Set<String> = []
    private var pushes: [String: Task<Void, Never>] = [:]
    private var lastPrune = Date.distantPast
    var sourceTasks: [String: Task<Void, Never>] = [:]
    var sourceRefresh: [String: Date] = [:]

    public init(root: URL = IslandPaths.root, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                defaults: UserDefaults = .standard) {
        self.root = root
        self.home = home
        self.defaults = defaults
        self.files = UsageFiles(root)
        self.vault = UsageVault(root: root)
        self.library = SoundLibrary(root: root)
        self.audio = SoundPlayer(root: root)
        self.preferences = UsagePreferences.load(from: defaults)
        self.index = UsageIndex(home: home, root: root)
    }

    deinit {
        timer?.cancel()
        scan?.cancel()
        for task in pushes.values { task.cancel() }
        for task in sourceTasks.values { task.cancel() }
        if let lock { close(lock) }
    }

    public func start() {
        guard !running, !isPreview else { return }
        do {
            try files.prepare()
            guard let lease = files.takeLock(create: true) else {
                errorText = uText("已有另一个 Island 在处理用量。", "Another Island is processing usage.")
                return
            }
            lock = lease
            running = true
            errorText = ""
            startedAt = Date()
            environment.start()
            saveManifest()
            alertBook = files.load(UsageAlertBook.self, "alerts.json") ?? .init()
            lastReadings = files.load([String: UsageReading].self, "latest.json") ?? [:]
            // Restored snapshots describe a past observation. Do not announce
            // their existing threshold crossings as new activity at startup.
            for value in lastReadings.values {
                alertBook.restore(value, preferences: preferences, at: startedAt)
            }
            rebuild()
            tick()
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2), tolerance: .milliseconds(200))
                    if Task.isCancelled { break }
                    guard let self else { break }
                    self.tick()
                }
            }
        } catch {
            errorText = uText("无法打开本地用量目录。", "Could not open the usage folder.")
        }
    }

    public func stop() {
        guard running else { return }
        running = false
        cancelCardRefreshes()
        timer?.cancel()
        timer = nil
        scan?.cancel()
        scan = nil
        for task in pushes.values { task.cancel() }
        for task in sourceTasks.values { task.cancel() }
        pushes = [:]
        sourceTasks = [:]
        networkBusy = []
        mobileSessions = []
        environment.stop()
        audio.stop()
        persist()
        if let lock { close(lock); self.lock = nil }
        isRefreshing = false
        nextScan = .distantPast
        forceNextScan = false
        pending = []
        desktopReadings = []
        quotaPace = QuotaPace()
        clearCardAccounts()
    }

    public func refresh(includingAntigravity: Bool = true) {
        guard running, !isPreview, preferences.enabled, refreshingCards.isEmpty, batchTasks.isEmpty else { return }
        let previous = Dictionary(uniqueKeysWithValues: dashboardReadings.map { ($0.id, $0.updatedAt) })
        drain()
        refreshNetwork(force: true)
        if includingAntigravity { refreshLocalAntigravityIfAvailable() }
        beginScan(full: true)

        // One scan for all local cards. Observe the requests already launched
        // above, so an account group never multiplies network or CLI calls.
        let groups = QuotaInventory.groups(dashboardReadings)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        refreshingCards = Set(groups.flatMap { $0.accounts.map(\.id) })
        for group in groups {
            let provider = group.id
            let ids = group.accounts.map(\.id)
            let request = sourceTasks[provider]
            let usesScan = !preferences.sources.contains { $0.id == provider }
            for id in ids { clearFeedback(id) }
            batchTasks[provider] = Task { [weak self] in
                await request?.value
                // A manual refresh during an incremental scan schedules a second,
                // full pass. Keep the indicator until that pass also finishes.
                if usesScan {
                    while !Task.isCancelled, let scan = self?.scan { await scan.value }
                }
                // Very fast local reads should still provide visible feedback.
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                self.batchTasks[provider] = nil
                self.refreshingCards.subtract(ids)
                guard self.running, self.preferences.tracks(provider) else { return }
                for id in ids {
                    guard let latest = self.dashboardReadings.first(where: { $0.id == id }) else { continue }
                    self.showFeedback(self.result(for: latest, since: previous[id]), id: id)
                }
            }
        }
    }

    private func result(for latest: UsageReading, since previous: Date?) -> CardResult {
        if latest.updatedAt > (previous ?? .distantPast) { return .updated }
        return refreshError(for: latest) == nil ? .unchanged : .failed
    }

    private func clearFeedback(_ id: String) {
        feedbackTasks.removeValue(forKey: id)?.cancel()
        if cardResults[id] != nil { cardResults[id] = nil }
    }

    private func showFeedback(_ result: CardResult, id: String) {
        clearFeedback(id)
        cardResults[id] = result
        feedbackTasks[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.cardResults[id] = nil
            self?.feedbackTasks[id] = nil
        }
    }

    private func cancelCardRefreshes() {
        for task in batchTasks.values { task.cancel() }
        for task in feedbackTasks.values { task.cancel() }
        batchTasks.removeAll()
        feedbackTasks.removeAll()
        if !refreshingCards.isEmpty { refreshingCards.removeAll() }
        if !cardResults.isEmpty { cardResults.removeAll() }
    }

    func cardBusy(_ reading: UsageReading) -> Bool {
        refreshingCards.contains(reading.id) || networkBusy.contains(reading.provider) || batchTasks[reading.provider] != nil
    }

    func individualBusy(_ reading: UsageReading) -> Bool {
        refreshingCards.contains(reading.id) && batchTasks[reading.provider] == nil
    }

    func clearCardAccounts() {
        directoryVersion &+= 1
        directoryTime = .distantPast
        directoryKey = []
        cardAccounts = .init()
    }

    func updateCardAccounts(force: Bool = false) async {
        guard running, !isPreview, preferences.enabled, !preferences.hideAccountEmails else { return }
        let key = cardDirectoryKey
        guard force || key != directoryKey || Date().timeIntervalSince(directoryTime) > 60 else { return }
        directoryVersion &+= 1
        let version = directoryVersion
        let lookup = Task.detached(priority: .utility) { [home, readings = dashboardReadings, desktopReadings] in
            QuotaAccounts.resolve(home: home, readings: readings, desktop: desktopReadings)
        }
        let accounts = await withTaskCancellationHandler(
            operation: { await lookup.value }, onCancel: { lookup.cancel() })
        guard running, version == directoryVersion, !Task.isCancelled, !preferences.hideAccountEmails,
            cardDirectoryKey == key
        else { return }
        cardAccounts = accounts
        directoryKey = key
        directoryTime = Date()
    }

    var cardDirectoryKey: [String] {
        if preferences.hideAccountEmails { return [] }
        return (readings + desktopReadings).map { r in
            let windows = r.windows.compactMap { $0.resetsAt.map { String($0.timeIntervalSince1970) } }.joined(
                separator: ",")
            let stamp = ["cursor", "claude"].contains(r.provider) ? String(r.updatedAt.timeIntervalSince1970) : ""
            return [r.id, r.desktopReference ?? "", r.origin ?? "", r.provider == "agy" ? windows : "", stamp].joined(
                separator: "|")
        }.sorted()
    }

    func cardLabel(_ item: UsageReading) -> String {
        let manual = preferences.accountNames[item.id]?.nonempty
        let member = preferences.sources.first(where: { $0.id == item.provider && $0.kind == .cursorTeam })?.userID
        let cliAddress = codexSnapshot?.reading.id == item.id ? codexSnapshot?.loginEmail : nil
        let resolved = cardAccounts.addresses[item.id]
        let address = resolved ?? cliAddress ?? QuotaAccounts.email(member) ?? QuotaAccounts.email(item.account)
        if preferences.hideAccountEmails {
            if let manual, !manual.contains("@") { return manual }
            if address != nil || manual?.contains("@") == true
                || ["codex", "agy", "claude", "cursor"].contains(item.provider)
            {
                return anonymousAccount(item.id)
            }
        } else if let address {
            return address
        }
        return accountTitle(item).nonempty ?? item.observedSource ?? item.name
    }

    private func anonymousAccount(_ id: String) -> String {
        let number = accountNumbers[id] ?? accountNumbers.count + 1
        if accountNumbers[id] == nil { accountNumbers[id] = number }
        return uText("账号", "Account") + " \(number)"
    }

    /// A known Claude plan may have no live windows just after reset.
    /// Keep the gap visible only in the dashboard, never as a numeric quota.
    var dashboardReadings: [UsageReading] {
        guard preferences.tracks("claude"), !readings.contains(where: { $0.provider == "claude" }),
              let history = desktopReadings.first(where: { $0.provider == "claude" && $0.account.isEmpty }),
              history.observedFiveHour == true, let previous = lastReadings[history.id],
              previous.origin == "migration", abs(previous.updatedAt.timeIntervalSince(history.updatedAt)) < 1
        else { return readings }
        var empty = history
        empty.windows = []
        return readings + [empty]
    }

    enum CardResult: Equatable { case updated, unchanged, failed }

    /// Refresh just the selected source. No global preference or account switching.
    func refreshCard(_ item: UsageReading) async -> CardResult {
        guard running, !isPreview, preferences.tracks(item.provider),
            dashboardReadings.contains(where: { $0.id == item.id }), !cardBusy(item)
        else { return .unchanged }
        refreshingCards.insert(item.id)
        clearFeedback(item.id)
        defer { refreshingCards.remove(item.id) }
        let outcome = await readCard(item)
        if running && preferences.tracks(item.provider) && !Task.isCancelled {
            showFeedback(outcome, id: item.id)
        }
        return outcome
    }

    private func readCard(_ item: UsageReading) async -> CardResult {
        if let source = preferences.sources.first(where: { $0.id == item.provider }), source.kind != .script {
            refreshSource(source)
            await sourceTasks[source.id]?.value
        } else if item.provider == "agy", item.account.isEmpty, AntigravityQuotaCLI.localExecutable(in: home) != nil {
            refreshLocalAntigravityIfAvailable()
            await sourceTasks["agy"]?.value
            await reloadDesktop()
        } else if item.provider == "codex", item.account.hasPrefix("ID · ") {
            let route = await Task.detached(priority: .userInitiated) { [home] in
                QuotaAccounts.orca("codex", home: home).flatMap {
                    QuotaAccounts.codexRoutes($0, home: home)[item.account]
                }
            }.value
            guard running, preferences.tracks(item.provider) else { return .unchanged }
            if let route {
                do {
                    var snapshot = try await Task.detached(priority: .userInitiated) { [home] in
                        try CodexQuota(home: home).query(route: route)
                    }.value
                    guard running, preferences.tracks(item.provider), readings.contains(where: { $0.id == item.id })
                    else { return .unchanged }
                    snapshot.reading.account = item.account
                    accept(.init(source: "codex", reading: snapshot.reading), baseline: true)
                } catch { return .failed }
            } else {
                beginScan(full: true)
                await scan?.value
            }
        } else if item.provider == "codex" && preferences.localCodexRefresh {
            refreshCodex(manual: true, allowAutoUse: false)
            await sourceTasks["codex"]?.value
        } else {
            drain()
            if item.provider == "codex" || item.provider == "claude" {
                beginScan(full: true)
                await scan?.value
            } else {
                await reloadDesktop()
            }
        }
        await updateCardAccounts(force: true)
        guard let latest = readings.first(where: { $0.id == item.id }) else { return .unchanged }
        return result(for: latest, since: item.updatedAt)
    }

    private func reloadDesktop() async {
        let disabled = preferences.disabledProviders
        let entries = await index.desktopQuotas(disabled: disabled)
        guard running, preferences.enabled, preferences.disabledProviders == disabled else { return }
        desktopReadings = entries
        rebuild()
    }

    public func setActiveAgent(_ agent: String) {
        setActiveAgent(agent, account: "")
    }

    public func setActiveAgent(_ agent: String, account: String) {
        let family = agent == "claude-desktop" ? "claude" : agent.lowercased()
        if activeAgent != family || activeAccount != account {
            if activeAgent != family { activeAgent = family }
            if activeAccount != account { activeAccount = account }
            if selected != nil { selected = nil }
        }
    }

    public var preferredReading: UsageReading? {
        guard preferences.enabled else { return nil }
        let requested = selected ?? preferences.preferredProvider
        if requested != "auto" {
            return readings.first { $0.id == requested || $0.provider == requested }
        }
        if let binding = preferences.bindings[activeAgent],
           let match = readings.first(where: { $0.id == binding || $0.provider == binding }) { return match }
        let provider = activeAgent == "antigravity" ? "agy" : activeAgent
        if !activeAccount.isEmpty, let match = readings.first(where: { $0.account == activeAccount && $0.provider == provider }) { return match }
        return readings.first { $0.provider == provider } ?? readings.first
    }

    public func cycleProvider() {
        guard !readings.isEmpty else { selected = nil; return }
        guard let previous = readings.firstIndex(where: { $0.id == preferredReading?.id }) else { selected = readings[0].id; return }
        selected = readings[(previous + 1) % readings.count].id
    }

    public func selectProvider(_ id: String?) { selected = id }

    public func accountTitle(_ reading: UsageReading) -> String {
        accountTitle(provider: reading.provider, account: reading.account)
    }

    public func accountTitle(provider: String, account: String) -> String {
        let id = UsageReading.id(provider, account)
        let title = preferences.accountNames[id]?.nonempty ?? account
        guard preferences.hideAccountEmails, title.contains("@") else { return title }
        return anonymousAccount(id)
    }

    public func shouldPresent(_ event: IslandEvent, muted: Bool = false) -> Bool {
        SessionNotificationGate.allows(event, preferences: preferences, muted: muted || externalQuiet || isQuiet)
    }

    public func notify(_ event: IslandEvent, muted: Bool = false) {
        guard !isPreview, running else { return }
        if let json = event.metadata["usageJSON"], preferences.enabled { receiveUsage(json, event: event) }
        if event.phase.active || event.phase == .ended { withdraw(event.key) }
        guard let sound = gate.next(event), !muted, !externalQuiet,
              event.parentKey == nil || event.isAttention || preferences.notifyChildren else { return }
        if !isQuiet { audio.play(sound, preferences: preferences) }
        if preferences.barkEnabled, !preferences.barkAwayOnly || isAway,
           let message = BarkMessage(event: event, detailed: preferences.barkDetailed, hideEmails: preferences.hideAccountEmails),
           preferences.barkEvents.contains(message.category) {
            mobileSessions.insert(message.id)
            send(message)
        }
    }

    public func postSystemBanner(id: String, title: String, message: String) {
        guard running, preferences.macBanners, !isQuiet, !externalQuiet, !isPreview else { return }
        NotificationEnvironment.postBanner(id: id, title: title, body: message)
    }

    public func withdraw(_ key: String) {
        guard preferences.barkEnabled, !mobileSessions.isEmpty else { return }
        let id = localID(key)
        if mobileSessions.remove(id) != nil {
            send(.init(id: id, category: "", title: "", body: "", remove: true))
        }
    }

    private func send(_ message: BarkMessage) {
        guard !isPreview, preferences.barkEnabled, preferences.barkConfigured else { return }
        let previous = pushes[message.id]
        let task = Task { [weak self, vault] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                let config = try JSONDecoder().decode(BarkConfiguration.self, from: vault.get("bark"))
                try await message.send(config: config)
                if self?.barkStatus.isEmpty == false { self?.barkStatus = "" }
            } catch {
                self?.barkStatus = (error as? BarkError)?.message ?? uText("需要重新连接", "Reconnect Bark")
            }
        }
        pushes[message.id] = task
        if pushes.count > 256 {
            pushes = pushes.filter { mobileSessions.contains($0.key) }
        }
    }

    public func ingestUsage(_ event: IslandEvent) {
        guard running, preferences.enabled, !isPreview, let json = event.metadata["usageJSON"] else { return }
        receiveUsage(json, event: event)
    }

    private func receiveUsage(_ json: String, event: IslandEvent) {
        let bytes = Data(json.utf8)
        guard bytes.count <= 65_536 else { return }
        if let source = event.metadata["usageSource"], preferences.sources.contains(where: { $0.kind == .script && $0.id == source }),
           let item = try? UsagePayload.parse(bytes, source: source, now: event.timestamp) {
            accept(item)
            return
        }
        guard let data = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return }
        let account = event.metadata["account"] ?? event.metadata["remote"] ?? ""
        let reading: UsageReading?
        switch event.agent {
        case "codex": reading = ProviderDecoder.codex(data, account: account, now: event.timestamp)
        case "claude", "claude-desktop": reading = ProviderDecoder.claude(data, account: account, now: event.timestamp)
        default: reading = nil
        }
        if let reading {
            if event.initial {
                if ingest(reading, baseline: true) { rebuild(); persist() }
            } else {
                accept(.init(source: reading.provider, reading: reading, timestamp: event.timestamp))
            }
        }
    }

    private func tick() {
        guard running else { return }
        updateEnvironment()
        guard preferences.enabled else { return }
        drain()
        let now = Date()
        if now >= nextScan { beginScan(full: false) }
        if now.timeIntervalSince(lastPrune) > 30 {
            lastPrune = now
            refreshNetwork(force: false)
            let current = lastReadings.values.filter { preferences.tracks($0.provider) && ($0.validUntil ?? .distantFuture) > now }
            for item in current where item.origin != "migration" {
                let alarms = alertBook.evaluate(item, preferences: preferences, at: now)
                if !alarms.isEmpty { enqueue(alarms); persist() }
            }
            rebuild()
        } else if readings.contains(where: { reading in
            (reading.validUntil ?? .distantFuture) <= now ||
            (reading.resetCards?.earliestExpiry ?? .distantFuture) <= now ||
            reading.windows.contains { ($0.resetsAt ?? .distantFuture) <= now }
        }) {
            rebuild()
        }
        deliverIfReady()
    }

    private func updateEnvironment() {
        if running { environment.update(preferences) }
        let quiet = externalQuiet || environment.quiet
        if isQuiet != quiet { isQuiet = quiet }
        if isAway != environment.away { isAway = environment.away }
    }

    private func applyChanges(from old: UsagePreferences) {
        if !preferences.enabled || preferences.hideAccountEmails || preferences.disabledProviders != old.disabledProviders {
            clearCardAccounts()
        }
        if preferences.preferredProvider != old.preferredProvider || preferences.bindings != old.bindings { selected = nil }
        if preferences.sources != old.sources || preferences.enabled != old.enabled || preferences.disabledProviders != old.disabledProviders {
            cancelCardRefreshes()
            saveManifest()
            for source in old.sources where !preferences.sources.contains(where: { $0.id == source.id }) {
                lastReadings = lastReadings.filter { $0.value.provider != source.id }
                lastError.removeValue(forKey: source.id)
                alertBook.forget(source.id)
            }
            for key in Array(sourceTasks.keys) where !preferences.tracks(key) {
                sourceTasks.removeValue(forKey: key)?.cancel()
                networkBusy.remove(key)
            }
            pending.removeAll { !preferences.tracks($0.provider) }
            rebuild()
            if !preferences.enabled {
                scan?.cancel()
                scan = nil
                isRefreshing = false
                buckets = []
            } else {
                nextScan = .distantPast
                if preferences.disabledProviders != old.disabledProviders || preferences.enabled != old.enabled { beginScan(full: true) }
            }
            persist()
        }
        if !preferences.soundsEnabled && old.soundsEnabled { audio.stop() }
        if !preferences.barkEnabled && old.barkEnabled {
            for task in pushes.values { task.cancel() }
            pushes = [:]
            mobileSessions = []
        }
        if !preferences.localCodexRefresh && old.localCodexRefresh {
            sourceTasks.removeValue(forKey: "codex")?.cancel()
            networkBusy.remove("codex")
            codexSnapshot = nil
            codexRefreshError = nil
            codexStatus = ""
        }
        if preferences.localCodexRefresh && !old.localCodexRefresh { refreshCodex(manual:true) }
        updateEnvironment()
    }

    private func saveManifest() {
        var allowed: [String: Bool] = [:]
        for source in preferences.sources where source.kind == .script { allowed[source.id] = source.enabled && preferences.enabled }
        try? files.write(UsageManifest(allowed: allowed), "manifest.json")
    }

    private func beginScan(full: Bool) {
        guard running, preferences.enabled else { return }
        guard scan == nil else { forceNextScan = forceNextScan || full; return }
        // Background probes with no new data should not invalidate every observer.
        if full || nextScan == .distantPast { isRefreshing = true }
        let disabled = preferences.disabledProviders
        scan = Task(priority: .utility) { [weak self, index] in
            let snapshots = await index.desktopQuotas(disabled: disabled)
            if !Task.isCancelled, let center = self, center.running, center.preferences.enabled,
                disabled == center.preferences.disabledProviders, snapshots != center.desktopReadings {
                center.desktopReadings = snapshots
                center.rebuild()
            }
            var force = full
            repeat {
                let result = await index.scan(disabled: disabled, full: force)
                guard !Task.isCancelled, let self, self.running, self.preferences.enabled else { return }
                if let result {
                    if result.pending > 0 && !self.isRefreshing { self.isRefreshing = true }
                    if self.filesPending != result.pending { self.filesPending = result.pending }
                    if self.unreadable != result.unreadable { self.unreadable = result.unreadable }
                    if result.hasSnapshot, disabled == self.preferences.disabledProviders {
                        self.buckets = result.buckets
                    }
                    var changed = false
                    for item in result.readings {
                        changed = self.ingest(item, baseline: item.updatedAt < self.startedAt) || changed
                    }
                    if changed { self.rebuild(); self.persist() }
                }
                force = false
                if result?.pending ?? 0 == 0 { break }
                try? await Task.sleep(for: .milliseconds(150))
            } while !Task.isCancelled
            guard !Task.isCancelled, let self else { return }
            self.scan = nil
            if self.isRefreshing { self.isRefreshing = false }
            self.nextScan = Date().addingTimeInterval(8)
            if self.forceNextScan {
                self.forceNextScan = false
                self.beginScan(full: true)
            }
        }
    }

    private func drain() {
        let incoming = files.drain()
        guard !incoming.isEmpty else { return }
        var changed = false
        for item in incoming {
            guard item.source == "claude" || preferences.sources.contains(where: { $0.kind == .script && $0.id == item.source }) else { continue }
            if accept(item, save: false) { changed = true }
        }
        if changed { rebuild(); persist() }
    }

    @discardableResult func accept(_ item: UsageEnvelope, save: Bool = true, baseline: Bool = false) -> Bool {
        guard preferences.tracks(item.source) else { return false }
        if let failure = item.failure {
            guard item.timestamp >= (latest(item.source)?.updatedAt ?? .distantPast) else { return false }
            if lastError[item.source] != failure {
                lastError[item.source] = failure
                if item.source == "agy" { rebuild() }
            }
            return false
        }
        guard let reading = item.reading, reading.provider == item.source, reading.hasValue,
              reading.updatedAt <= Date().addingTimeInterval(120),
              reading.updatedAt >= (lastReadings[reading.id]?.updatedAt ?? .distantPast) else { return false }
        if lastError[item.source] != nil { lastError.removeValue(forKey: item.source) }
        guard ingest(reading, baseline: baseline || item.timestamp < startedAt) else { return false }
        if save { rebuild(); persist() }
        return true
    }

    @discardableResult private func ingest(_ reading: UsageReading, baseline: Bool) -> Bool {
        guard preferences.tracks(reading.provider), reading.hasValue, reading.updatedAt <= Date().addingTimeInterval(120),
              reading.updatedAt > (lastReadings[reading.id]?.updatedAt ?? .distantPast) else { return false }
        var value = reading
        if let old = lastReadings[value.id] {
            if value.resetCards == nil { value.resetCards = old.resetCards }
            if value.provider == "claude", old.origin == value.origin,
                old.desktopReference == value.desktopReference, old.plan == value.plan {
                // Remember the presence of a short window, never its old percentage.
                if (!value.account.isEmpty || value.desktopReference != nil), value.observedFiveHour == nil,
                    !value.windows.contains(where: { $0.label == "5h" }),
                    old.observedFiveHour == true || old.windows.contains(where: { $0.label == "5h" }) {
                    value.observedFiveHour = true
                }
                // An undated window expires relative to its sample time. A newer
                // observation with the same percentage can therefore restore it.
                var comparable = old
                comparable.updatedAt = value.updatedAt
                if comparable == value && value.windows.allSatisfy({ $0.resetsAt != nil || $0.observedAt != nil }) {
                    return false
                }
            }
        }
        lastReadings[value.id] = value
        enqueue(alertBook.evaluate(value, preferences: preferences, at: Date(), baseline: baseline))
        return true
    }

    private func rebuild() {
        let visible = QuotaInventory.resolve(stored: Array(lastReadings.values), desktop: desktopReadings,
            preferences: preferences, agyFailed: lastError["agy"] != nil, now: Date())
        if readings != visible {
            quotaPace.observe(visible, at: Date())
            readings = visible
            if !directoryKey.isEmpty && directoryKey != cardDirectoryKey { clearCardAccounts() }
        }
        if let selected, !visible.contains(where: { $0.id == selected || $0.provider == selected }) { self.selected = nil }
    }

    /// A replacement key can belong to another account. Never label the old
    /// account's balance or pending alerts as the new account while refreshing.
    func forgetSourceSnapshot(_ provider: String) {
        guard provider.hasPrefix("custom.") else { return }
        lastReadings = lastReadings.filter { $0.value.provider != provider }
        lastError.removeValue(forKey:provider)
        pending.removeAll { $0.provider == provider }
        alertBook.forget(provider)
        rebuild()
        if running { persist() }
    }

    func latest(_ provider: String) -> UsageReading? {
        lastReadings.values.filter { $0.provider == provider }.max { $0.updatedAt < $1.updatedAt }
    }

    private func persist() {
        guard !isPreview else { return }
        try? files.write(lastReadings, "latest.json")
        try? files.write(alertBook, "alerts.json")
    }

    private func enqueue(_ items: [UsageAlert]) {
        for alert in items {
            if preferences.barkEnabled && preferences.barkEvents.contains("usage") && (!preferences.barkAwayOnly || isAway) {
                let title = preferences.hideAccountEmails ? BarkMessage.hideAddresses(alert.title) : alert.title
                let body = preferences.hideAccountEmails ? BarkMessage.hideAddresses(alert.message) : alert.message
                send(.init(id: localID(alert.notificationKey), category: "usage", title: title, body: body))
            }
            pending.removeAll { $0.notificationKey == alert.notificationKey }
            pending.append(alert)
            if pending.count > 50 { pending.removeFirst() }
        }
        deliverIfReady()
    }

    private func deliverIfReady() {
        guard running, !isQuiet, !isAway, !externalQuiet, nextAlert < Date() else { return }
        while !pending.isEmpty {
            let item = pending.removeFirst()
            guard preferences.tracks(item.provider) else { continue }
            if item.kind != .restored, let date = item.expiresAt, date <= Date() { continue }
            onAlert?(item)
            let gate = item.kind == .exhausted ? 100 : preferences.warningThresholds.filter { Double($0) <= (item.percent ?? 0) }.max()
            if gate.map({ !preferences.mutedThresholds.contains($0) }) ?? true {
                audio.play([.restored, .cardsAdded].contains(item.kind) ? .usageReset : .usageWarning, preferences: preferences)
            }
            nextAlert = Date().addingTimeInterval(4)
            break
        }
    }

    public static func preview() -> UsageCenter {
        let center = UsageCenter(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        center.isPreview = true
        center.preferences = .init()
        let now = Date()
        center.readings = [
            .init(provider: "claude", account: "Personal", plan: "Pro",
                  windows: [.init(label: "5h", usedPercent: 6, resetsAt: now.addingTimeInterval(13_380)),
                            .init(label: "7d", usedPercent: 37, resetsAt: now.addingTimeInterval(504_000))],
                  resetCards: .init(count: 1, earliestExpiry: now.addingTimeInterval(360_000))),
            .init(provider: "codex", account: "Work", plan: "Plus",
                  windows: [.init(label: "5h", usedPercent: 85, resetsAt: now.addingTimeInterval(3600)),
                            .init(label: "7d", usedPercent: 48, resetsAt: now.addingTimeInterval(245_000))])
        ]
        var example = UsageReading(provider: "agy", name: "Antigravity", plan: "CLI",
            windows: [.init(label: "Gemini 5h", usedPercent: 22, resetsAt: now.addingTimeInterval(10800)),
                      .init(label: "Gemini 7d", usedPercent: 32, resetsAt: now.addingTimeInterval(345600)),
                      .init(label: "Claude & GPT 7d", usedPercent: 63, resetsAt: now.addingTimeInterval(259200))])
        example.origin = "agy-cli"
        var previous = UsageReading(provider: "cursor", name: "Cursor",
            windows: [.init(label: "Cursor Models", usedPercent: 16, resetsAt: now.addingTimeInterval(259200)),
                      .init(label: "Other Models", usedPercent: 43, resetsAt: now.addingTimeInterval(864000))],
            updatedAt: now.addingTimeInterval(-7200))
        previous.origin = "orca"
        center.readings.append(contentsOf: [example, previous])
        center.readings.append(.init(provider:"codex", account:"Studio", plan:"Plus",
            windows:[.init(label:"7d",usedPercent:34,resetsAt:now.addingTimeInterval(460_800))]))
        // A faster synthetic 5h window illustrates the early-exhaustion indicator.
        var earlier = center.readings[1]
        earlier.updatedAt = now.addingTimeInterval(-600)
        earlier.windows[0].usedPercent = 81
        center.quotaPace.observe([earlier], at: now)
        center.quotaPace.observe(center.readings, at: now)
        center.buckets = (0..<160).map { i in
            let offset = i * 7 % 95
            let n = 400 * (i * 17 % 27 + 1)
            let date = now.addingTimeInterval(-Double(offset * 86_400 + i * 3_600 % 40_000))
            let first = i % 3 == 0
            return UsageBucket(provider: first ? "claude" : "codex", account: first ? "Personal" : "Work",
                               model: first ? "claude-sonnet-4-6" : "gpt-6.3-astra", session: "\(i)", date: date,
                               tokens: .init(input: n, output: n / 3, cacheRead: 4 * n, reasoning: n / 4),
                               messages: n / 320, skills: [first ? "code-review" : "build": i % 3 + 1])
        }
        return center
    }
}
