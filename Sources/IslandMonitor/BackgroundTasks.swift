import Foundation
import Darwin
import SwiftUI
import AppKit
import IslandCore

public struct BackgroundTaskInfo: Identifiable, Equatable, Sendable {
    public var id: String { "\(pid)-\(process.started)" }
    public var pid: Int32 { process.pid }
    public var startedAt: Date { process.startDate }
    public var ports: [Int] { addresses.keys.sorted() }
    public let eventKey: String
    public let project: String
    public let command: String
    public let directory: String
    public let canStop: Bool

    let process: ProcessIdentity
    let owner: ProcessIdentity?
    let chain: [ProcessIdentity]
    let addresses: [Int: String]

    public func localURL(port: Int) -> URL? {
        guard (1...65535).contains(port), let address = addresses[port],
              address == "[::1]" || address.matches(#"^127(?:\.[0-9]{1,3}){3}$"#) else { return nil }
        return URL(string: "http://\(address):\(port)")
    }
}

public enum BackgroundTaskError: LocalizedError, Equatable {
    case needsConfirmation
    case notOwned
    case noLongerRunning
    case refused
    case changedPort

    public var errorDescription: String? {
        switch self {
        case .needsConfirmation: return IslandText.t("请先确认停止该任务。", "Confirm before stopping this command.")
        case .notOwned: return IslandText.t("无法确认此进程归属，只能查看。", "Process ownership is uncertain. This task is read-only.")
        case .noLongerRunning: return IslandText.t("原进程已退出或发生变化。", "The original process exited or changed.")
        case .refused: return IslandText.t("系统未能停止此进程。", "macOS couldn't stop this process.")
        case .changedPort: return IslandText.t("端口已关闭或不再属于此进程。", "The port closed or its owner changed.")
        }
    }
}

public enum BackgroundTasks {
    public static func discover(for event: IslandEvent) async -> [BackgroundTaskInfo] {
        await discover(for: [event])
    }

    static func eligible(_ event: IslandEvent) -> Bool {
        event.metadata["remote"]?.isEmpty != false && event.metadata["demo"] == nil &&
            !["ssh", "demo", "custom"].contains(event.metadata["source"] ?? "") &&
            event.phase != .ended && event.cwd.hasPrefix("/") && event.cwd != "/"
    }

    public static func discover(for events: [IslandEvent]) async -> [BackgroundTaskInfo] {
        if Task.isCancelled || !events.contains(where: eligible) { return [] }
        return await Task.detached(priority: .utility) {
            let table = ProcessIdentity.all()
            return scan(events: events, table: table, now: Date(), directory: { $0.cwd }, listeners: { $0.listeners() })
        }.value
    }

    /// Only permit user-initiated stops for descendants whose complete process lineage
    /// and start times can be revalidated. Directory-only matches are display-only.
    public static func stop(_ task: BackgroundTaskInfo, confirmed: Bool) async throws {
        try await Task.detached(priority: .userInitiated) {
            try validateStop(task, confirmed: confirmed, lookup: ProcessIdentity.get, directory: { $0.cwd })
            guard kill(task.pid, SIGTERM) == 0 else {
                throw errno == ESRCH ? BackgroundTaskError.noLongerRunning : BackgroundTaskError.refused
            }
        }.value
    }

    @MainActor public static func open(port: Int, on task: BackgroundTaskInfo) async throws {
        guard let url = task.localURL(port: port), let expected = task.addresses[port] else { throw BackgroundTaskError.changedPort }
        let valid = await Task.detached(priority: .utility) {
            guard let current = ProcessIdentity.get(task.pid), current == task.process else { return false }
            return current.listeners()[port] == expected
        }.value
        guard valid, NSWorkspace.shared.open(url) else { throw BackgroundTaskError.changedPort }
    }

    static func validateStop(_ task: BackgroundTaskInfo, confirmed: Bool,
                             lookup: (Int32) -> ProcessIdentity?, directory: (ProcessIdentity) -> String) throws {
        guard confirmed else { throw BackgroundTaskError.needsConfirmation }
        guard task.canStop, let owner = task.owner, owner.agent != nil, owner.uid == getuid(), task.pid != getpid(), task.pid > 1,
              !task.chain.isEmpty, task.chain.first?.pid == task.process.parent, task.chain.last == owner else {
            throw BackgroundTaskError.notOwned
        }
        var child = task.process
        for parent in task.chain {
            guard child.parent == parent.pid, parent.started <= child.started, parent.uid == getuid(), lookup(parent.pid) == parent
            else { throw BackgroundTaskError.noLongerRunning }
            child = parent
        }
        guard lookup(task.pid) == task.process, task.process.uid == getuid(), directory(task.process) == task.directory,
              lookup(task.pid)?.started == task.process.started else { throw BackgroundTaskError.noLongerRunning }
    }

    static func scan(events: [IslandEvent], table: [Int32: ProcessIdentity], now: Date,
                     directory: (ProcessIdentity) -> String, listeners: (ProcessIdentity) -> [Int: String]) -> [BackgroundTaskInfo] {
        let eligible = events.filter(Self.eligible)
        guard !eligible.isEmpty else { return [] }
        let directories = Dictionary(grouping: eligible, by: \.cwd)
        var roots: [Int32: [IslandEvent]] = [:]
        for event in eligible {
            guard let pid = Int32(event.metadata["pid"] ?? ""), let process = table[pid],
                  process.verifiedStart(for: event), process.agent == event.agent || process.likelyRuntime else { continue }
            roots[pid, default: []].append(event)
        }
        var matches = [BackgroundTaskInfo]()
        let userHome = FileManager.default.homeDirectoryForCurrentUser.path
        let commonDirectories = [userHome, "/tmp", "/private/tmp", "/var/tmp", "/Users", "/"]
        let knownServers: Set<String> = [
            "node", "bun", "deno", "python", "python3", "ruby", "php", "java", "dotnet", "uvicorn", "vite",
            "swift", "npm", "pnpm", "go", "cargo", "yarn", "http-server", "parcel", "next-server", "rails", "uv"
        ]
        for process in table.values {
            guard process.uid == getuid(), process.pid > 1, process.pid != getpid(), roots[process.pid] == nil,
                  process.agent == nil, now.timeIntervalSince(process.startDate) >= 1.5 else { continue }
            let name = process.name.lowercased()
            let server = knownServers.contains(name) || process.likelyRuntime || name.hasPrefix("next-server")
            let chain = process.ancestors(in: table)
            let lineage = chain.firstIndex { roots[$0.pid] != nil }
            if lineage == nil && !server { continue }
            let cwd = directory(process)
            guard cwd.hasPrefix("/") else { continue }
            var event: IslandEvent?
            var parent: ProcessIdentity?
            var parents = [ProcessIdentity]()
            if let level = lineage {
                let root = chain[level]
                let candidates = roots[root.pid] ?? []
                let matching = candidates.filter { cwd == $0.cwd || cwd.hasPrefix($0.cwd + "/") }
                if let first = matching.first, matching.count == 1 {
                    event = first
                    parent = root
                    parents = Array(chain.prefix(level + 1))
                }
            }
            if event == nil && !commonDirectories.contains(cwd) {
                if let candidates = directories[cwd], candidates.count == 1 { event = candidates.first }
            }
            guard let owner = event else { continue }
            let safeNames: Set<String> = ["git", "make", "cmake", "xcodebuild", "swift-build", "swift-test", "pytest", "cargo", "gradle"]
            let commandType = safeNames.contains(name) || server
            let ports = listeners(process)
            let isTask = parent != nil && commandType && now.timeIntervalSince(process.startDate) >= 3
            if ports.isEmpty && !isTask { continue }
            // Internal language servers and persistent MCP helpers often start adjacent
            // to the CLI. An early helper should never be offered as a stoppable task.
            let launchedAfterAgent = parent.map { process.started > $0.started && process.started - $0.started >= 2_000_000 } ?? false
            if parent != nil && !launchedAfterAgent && ports.isEmpty { continue }
            if parent != nil && parents.dropLast().contains(where: { $0.agent != nil }) { continue }
            let verified = owner.metadata["pidStartedMS"] != nil && parent?.agent == owner.agent && launchedAfterAgent
            let stoppable = verified && commandType && owner.metadata["source"] != "process"
            let command: String
            if !owner.command.isEmpty && owner.command.split(separator: " ").first.map({ ($0 as NSString).lastPathComponent.lowercased() }) == name &&
                abs(process.startDate.timeIntervalSince(owner.timestamp)) < 5 {
                command = MonitorText.clean(owner.command, max: 160)
            } else { command = process.name }
            matches.append(BackgroundTaskInfo(eventKey: owner.key, project: owner.projectName, command: command, directory: cwd,
                                              canStop: stoppable, process: process, owner: parent, chain: parents, addresses: ports))
        }
        // Attach ports opened by descendants to their command. Prefer the actual listener over wrappers.
        let parentsWithLiveServer = Set(matches.filter { !$0.ports.isEmpty }.flatMap { $0.chain.dropLast().map(\.pid) })
        return matches.filter { !$0.ports.isEmpty || !parentsWithLiveServer.contains($0.pid) }.sorted {
            if $0.ports.isEmpty != $1.ports.isEmpty { return !$0.ports.isEmpty }
            return $0.startedAt > $1.startedAt
        }
    }
}

/// One process snapshot serves the entire expanded panel. Matching together
/// also prevents directory-only listeners being attributed to several rows.
@MainActor public final class BackgroundTaskFeed: ObservableObject {
    struct Identity: Equatable {
        let key, cwd, pid, started, source: String
        init(_ event: IslandEvent) {
            key = event.key
            cwd = event.cwd
            pid = event.metadata["pid"] ?? ""
            started = event.metadata["pidStartedMS"] ?? ""
            source = event.metadata["source"] ?? ""
        }
    }

    @Published private(set) var tasks: [BackgroundTaskInfo] = []
    @Published private(set) var refreshing = false
    private var events: [IslandEvent] = []
    private var rows: [String: [BackgroundTaskInfo]] = [:]
    private var generation = 0
    private var scanNumber = 0
    private let discover: ([IslandEvent]) async -> [BackgroundTaskInfo]

    public init() {
        discover = { await BackgroundTasks.discover(for: $0) }
    }
    init(discover: @escaping ([IslandEvent]) async -> [BackgroundTaskInfo]) { self.discover = discover }

    static func identities(_ events: [IslandEvent]) -> [Identity] {
        events.filter(BackgroundTasks.eligible).map(Identity.init).sorted { $0.key < $1.key }
    }

    func tasks(for key: String?) -> [BackgroundTaskInfo] {
        if let key { return rows[key] ?? [] }
        return tasks
    }

    public func observer(for events: [IslandEvent]) -> some View {
        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            .task(id: Self.identities(events)) { await self.watch(events) }
    }

    func watch(_ input: [IslandEvent]) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let token = generation
        events = input.filter(BackgroundTasks.eligible)
        clear()
        guard !events.isEmpty else { return }
        defer {
            if token == generation {
                events.removeAll()
                clear()
            }
        }
        await refresh()
        while !Task.isCancelled && token == generation {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard token == generation else { return }
            if !refreshing { await refresh(silent: true) }
        }
    }
    private func clear() {
        rows.removeAll()
        if !tasks.isEmpty { tasks = [] }
        if refreshing { refreshing = false }
    }
    func refresh(silent: Bool = false) async {
        guard !events.isEmpty, !Task.isCancelled else { return }
        let token = generation
        scanNumber &+= 1
        let number = scanNumber
        if !silent && !refreshing { refreshing = true }
        let next = await discover(events)
        guard token == generation, number == scanNumber, !events.isEmpty else { return }
        if refreshing { refreshing = false }
        guard !Task.isCancelled, next != tasks else { return }
        rows = Dictionary(grouping: next, by: \.eventKey)
        tasks = next
    }
}

/// A compact dark stack designed to sit under a single card or be used for all sessions.
/// It refreshes only while visible and never initiates a process signal without a confirmation.
@MainActor public struct BackgroundTasksView: View {
    private let standalone: [IslandEvent]?
    private let key: String?
    private let showEmpty: Bool
    @StateObject private var feed: BackgroundTaskFeed
    @State private var pending: BackgroundTaskInfo?
    @State private var notice = ""
    @State private var expanded = false
    private var tasks: [BackgroundTaskInfo] { feed.tasks(for: key) }
    private var refreshing: Bool { feed.refreshing }

    public init(event: IslandEvent, showEmpty: Bool = false) { self.init(events: [event], showEmpty: showEmpty) }
    public init(events: [IslandEvent], showEmpty: Bool = true) {
        self.standalone = events
        self.key = nil
        self.showEmpty = showEmpty
        self._feed = StateObject(wrappedValue: BackgroundTaskFeed())
    }
    public init(feed: BackgroundTaskFeed, key: String?) {
        self.standalone = nil
        self.key = key
        self.showEmpty = key == nil
        self._feed = StateObject(wrappedValue: feed)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if showEmpty || !tasks.isEmpty || !notice.isEmpty { panel }
        }
        .background { if let standalone { feed.observer(for: standalone) } }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "terminal").foregroundStyle(.white.opacity(0.6))
                Text(IslandText.t("后台任务", "Background tasks")).fontWeight(.medium)
                if !tasks.isEmpty { Text("\(tasks.count)").foregroundStyle(.white.opacity(0.5)).monospacedDigit() }
                Spacer()
                if refreshing {
                    ProgressView().controlSize(.mini)
                } else {
                    Button { Task { await refresh() } } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 22, height: 19).contentShape(Rectangle())
                    }
                    .help(IslandText.t("刷新", "Refresh"))
                    .accessibilityLabel(IslandText.t("刷新", "Refresh"))
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.76))
            if tasks.isEmpty && !refreshing {
                Text(IslandText.t("未发现后台命令或本地端口。", "No background commands or local ports."))
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.49))
            }
            ForEach(tasks.prefix(expanded ? tasks.count : 5)) { task in
                row(task)
            }
            if tasks.count > 5 {
                Button(expanded ? IslandText.t("收起", "Show less") : IslandText.t("查看全部 \(tasks.count) 项", "Show all \(tasks.count)")) {
                    expanded.toggle()
                }.foregroundStyle(Color.blue).font(.system(size: 11))
            }
            if !notice.isEmpty {
                Text(notice).font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.plain)
        .padding(10)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .environment(\.colorScheme, .dark)
        .alert(IslandText.t("停止后台命令？", "Stop background command?"),
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { task in
            Button(IslandText.t("停止", "Stop"), role: .destructive) {
                Task {
                    do {
                        try await BackgroundTasks.stop(task, confirmed: true)
                        notice = IslandText.t("已请求停止。", "Stop requested.")
                    } catch { notice = error.localizedDescription }
                    await refresh()
                }
            }
            Button(IslandText.t("取消", "Cancel"), role: .cancel) {}
        } message: { task in
            Text("\(task.command) · PID \(task.pid)\n\(task.directory)")
        }
    }

    private func row(_ task: BackgroundTaskInfo) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Circle().fill(Color(red: 0.2, green: 0.84, blue: 0.5)).frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(task.command).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    Text("PID \(task.pid)").font(.system(size: 10)).foregroundStyle(.white.opacity(0.4)).layoutPriority(1)
                }
                if !task.project.isEmpty && key == nil && standalone?.count != 1 {
                    Text(task.project).lineLimit(1).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                }
                if !task.ports.isEmpty {
                    LazyVGrid(columns: [.init(.adaptive(minimum: 68), spacing: 4, alignment: .leading)], alignment: .leading, spacing: 4) {
                        ForEach(task.ports, id: \.self) { port in
                            Button {
                                Task {
                                    do { try await BackgroundTasks.open(port: port, on: task) }
                                    catch { notice = error.localizedDescription }
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text(":\(String(port))").monospacedDigit()
                                    Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold))
                                }.font(.system(size: 11, weight: .medium)).foregroundStyle(Color(red: 0.42, green: 0.69, blue: 1))
                            }
                            .help(IslandText.t("在浏览器中打开", "Open in browser"))
                        }
                    }
                }
            }
            .help(task.directory)
            Spacer(minLength: 0)
            if task.canStop {
                Button { pending = task } label: {
                    Image(systemName: "stop.circle").foregroundStyle(.red.opacity(0.88))
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.help(IslandText.t("停止服务", "Stop service"))
                 .accessibilityLabel(IslandText.t("停止服务", "Stop service"))
            }
        }
        .foregroundStyle(.white.opacity(0.92))
    }

    @MainActor private func refresh() async { await feed.refresh() }
}
