import Foundation
import CoreServices
import IslandCore

public struct SessionMonitorOptions: Sendable {
    /// How much inactive history may be restored on launch. Open Orca turns survive this cutoff.
    public var lookback: TimeInterval
    public var maxLogs: Int
    public var processDiscovery: Bool
    public var includeClaudeDesktop: Bool
    public var includedAgents: Set<String>?
    public var additionalHomes: [String: [URL]]

    public init(lookback: TimeInterval = 60 * 60 * 2, maxLogs: Int = 64, processDiscovery: Bool = true,
                includedAgents: Set<String>? = nil, additionalHomes: [String: [URL]] = [:], includeClaudeDesktop: Bool = true) {
        self.lookback = lookback
        self.maxLogs = maxLogs
        self.processDiscovery = processDiscovery
        self.includeClaudeDesktop = includeClaudeDesktop
        self.includedAgents = includedAgents
        self.additionalHomes = additionalHomes
    }
}

/// A nil batch means a heartbeat, which still checks all sources for missed writes.
/// Watcher batches only address files already admitted by the catalog.
struct MonitorChanges {
    var rediscover = false
    var files = Set<URL>()
    var isEmpty: Bool { !rediscover && files.isEmpty }

    static let dropped = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs |
        kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
    static let structural = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated |
        kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
    private static let storeNames: Set<String> = [
        "agent-session-domain.db", "opencode.db", "state.db", "qwenwork.db", "agents.db",
        "conversation_summaries.db", "workbuddy.db", "mimocode.db"
    ]

    static func isCandidate(_ path: String) -> Bool {
        if path.hasSuffix(".jsonl") || path.hasSuffix(".zstd") || path.hasSuffix(".zst") { return true }
        if path.hasSuffix(".json") {
            return path.contains("/chats/") || path.contains("/sessions/") ||
                path.contains("/claude-code-sessions/") || path.contains("/local-agent-mode-sessions/")
        }
        if path.hasSuffix(".db") { return storeNames.contains((path as NSString).lastPathComponent) }
        return path.hasSuffix(".sqlite") && (path.contains("/state_") || path.contains("/goals_"))
    }
}

/// The same merge logic serves background observation and one-shot inspection.
/// A session has one key even when CLI history, native chat and a process all describe it.
struct SessionScanner {
    private var catalog: TranscriptCatalog
    private var transcripts: [URL: TranscriptCursor] = [:]
    private var databases: [DatabaseFeed: DatabaseCursor] = [:]
    private var feeds: [DatabaseFeed] = []
    private var watchedFiles: [String: URL] = [:]
    private var unavailable = Set<URL>()
    private var processes = ProcessIndex()
    private var chat = ClaudeChatPresence()
    private var registered: RegisteredProcesses
    private var lastDiscovery = Date.distantPast
    private var last: [String: IslandEvent] = [:]
    private var emptySince: [String: Date] = [:]
    private var started = false
    private var closedOrca: [String: Date] = [:]
    private var removedGoals: [String:Date] = [:]
    private var projections: [URL:DSHProjection] = [:]
    private(set) var trackedEvents: [String: IslandEvent] = [:]
    private(set) var bytesRead: Int = 0
    private(set) var observedRoots = Set<URL>()
    private let options: SessionMonitorOptions
    private let inspectProcesses: Bool

    init(home: URL, root: URL, options: SessionMonitorOptions) {
        self.options = options
        self.registered = RegisteredProcesses(home:home)
        self.inspectProcesses = options.processDiscovery &&
            home.resolvingSymlinksInPath().standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
        catalog = TranscriptCatalog(home: home, root: root, customHomes: options.additionalHomes, agents: options.includedAgents,
                                    includeClaudeDesktop: options.includeClaudeDesktop)
    }

    private mutating func watch(_ file: URL) {
        let path = file.path
        watchedFiles[path] = file
        // Foundation and FSEvents can disagree about /private on temporary volumes.
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") {
            watchedFiles[String(path.dropFirst("/private".count))] = file
        } else if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") {
            watchedFiles["/private" + path] = file
        }
    }

    func collect(path: String, flags: FSEventStreamEventFlags, into batch: inout MonitorChanges) {
        guard !batch.rediscover else { return }
        if flags & MonitorChanges.dropped != 0 || path.hasSuffix("/monitor-roots.json") {
            batch.rediscover = true
            return
        }
        let wal = path.hasSuffix("-wal")
        let base = wal ? String(path.dropLast(4)) : path
        if let file = watchedFiles[base] {
            // A WAL can be repeatedly created and removed while its main store stays put.
            let gone = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
            if !wal && flags & gone != 0 && FileStamp(file) == nil {
                batch.rediscover = true
            } else {
                batch.files.insert(file)
            }
        } else if flags & MonitorChanges.structural != 0 && MonitorChanges.isCandidate(base) {
            batch.rediscover = true
        }
    }

    mutating func poll(now: Date = Date(), rediscover: Bool = false, force: Bool = false,
                       changes: MonitorChanges? = nil) -> [IslandEvent] {
        let since = now.addingTimeInterval(-min(86400 * 14, max(60, options.lookback)))
        let discover = force || rediscover || changes?.rediscover == true || now.timeIntervalSince(lastDiscovery) >= 30
        let dirty = discover ? nil : changes?.files
        if discover {
            catalog.discover(since: since, now: now)
            observedRoots = catalog.roots
            lastDiscovery = now
            databases = databases.filter { catalog.stores.contains($0.key) }
            feeds = catalog.stores.sorted { $0.file.path < $1.file.path }
            watchedFiles.removeAll(keepingCapacity: true)
            for feed in feeds { watch(feed.file) }
        }
        var orca = [String: IslandEvent]()
        var index = [String: IslandEvent]()
        var goals = [String: IslandEvent]()
        var desktop = [String: IslandEvent]()
        var merged = [String: IslandEvent]()
        for feed in feeds {
            if dirty?.contains(feed.file) != false {
                databases[feed, default: DatabaseCursor(feed)].refresh(since: since, now: now, force: force)
            }
            guard let cursor = databases[feed] else { continue }
            for event in cursor.events.values where options.includedAgents?.contains(event.agent) != false {
                if feed.kind == .codex {
                    index[event.key] = event
                    if discover { catalog.addIndexedRollout(event) }
                } else if feed.kind == .goals {
                    goals[event.key] = event
                } else if event.metadata["desktopIndex"] == "true" {
                    Self.update(event,in:&desktop)
                } else if feed.kind == .orca {
                    orca[event.key] = event
                } else if event.timestamp >= since {
                    Self.update(event, in: &merged)
                }
            }
        }
        if discover {
            let candidates = catalog.takeCandidates(limit: min(256, max(1, options.maxLogs)))
            var keep = Set<URL>()
            for file in candidates {
                keep.insert(file.url)
                if transcripts[file.url] == nil { transcripts[file.url] = TranscriptCursor(file) }
            }
            // A long-running task can be in a rollout whose directory is older than the
            // history cutoff. Keep following a file which is still being appended.
            transcripts = transcripts.filter { url, cursor in
                keep.contains(url) || ((cursor.event?.phase.active == true || cursor.event?.isAttention == true)
                    && (cursor.stamp?.modified ?? .distantPast) > since)
            }
            for url in transcripts.keys { watch(url) }
            unavailable.removeAll(keepingCapacity: true)
        }
        bytesRead = 0
        let targets = dirty.map(Array.init) ?? Array(transcripts.keys)
        for url in targets {
            guard let cursor = transcripts[url] else { continue }
            guard let stamp = FileStamp(url), stamp.owner == getuid() else {
                unavailable.insert(url)
                continue
            }
            unavailable.remove(url)
            let reread = force || (discover && stamp == cursor.stamp && cursor.waitingMarkerChanged)
            if reread || stamp != cursor.stamp {
                autoreleasepool { transcripts[url]?.refresh(stamp, force: reread) }
                bytesRead += transcripts[url]?.bytesRead ?? 0
            }
            if cursor.file.agent == "dsh" {
                guard let event = transcripts[url]?.event,
                      let projection = DSHProjection.location(for: url, id: event.sessionID),
                      let state = FileStamp(projection), state.modified >= stamp.modified.addingTimeInterval(-10) else {
                    projections[url] = nil
                    continue
                }
                if projections[url]?.stamp != state { projections[url] = DSHProjection(file: projection, stamp: state) }
            }
        }
        for (url, cursor) in transcripts {
            guard !unavailable.contains(url), var event = cursor.event, let stamp = cursor.stamp,
                  event.timestamp >= since || stamp.modified >= since && event.phase.active else { continue }
            projections[url]?.apply(to: &event)
            if let hints = index[event.key] { event = Self.filling(event, from: hints) }
            if event.metadata["desktopIndex"] == "true" {
                Self.update(event,in:&desktop)
            } else { Self.update(event, in: &merged) }
        }
        if discover {
            projections = projections.filter { transcripts[$0.key] != nil }
            removedGoals = removedGoals.filter { $0.value >= since }
        }
        for (key, hints) in desktop {
            guard var event = merged[key] else {
                if hints.phase != .idle || !hints.title.isEmpty { merged[key] = hints }
                continue
            }
            let host = hints.metadata
            for name in ["host", "hostBundleID", "desktop_session_id", "desktopBridgeID", "desktopSubID", "claudeMode", "conversationID"] {
                if let value = host[name] { event.metadata[name] = value }
            }
            if !hints.title.isEmpty { event.title = hints.title }
            if event.model.isEmpty { event.model = hints.model }
            if event.cwd.isEmpty { event.cwd = hints.cwd }
            if hints.phase == .ended || (hints.phase == .waiting && hints.timestamp >= event.timestamp) {
                event.phase = hints.phase
                event.timestamp = max(event.timestamp, hints.timestamp)
            }
            merged[key] = event
        }
        for (key, native) in orca {
            // A local rollout is especially useful for cwd, token usage and diffs. The host
            // knows whether a tab is still open, and whether a turn is awaiting a person.
            var event = native
            if let file = merged[key] {
                let fileAhead = file.timestamp.timeIntervalSince(native.timestamp) > 3
                let waiting = file.phase.interactive && native.phase.active &&
                    native.timestamp.timeIntervalSince(file.timestamp) < 300
                let preferLog = waiting || (fileAhead && !native.phase.interactive)
                event = preferLog ? Self.filling(file, from: native) : Self.filling(native, from: file)
                if !native.title.isEmpty { event.title = native.title }
                if !file.cwd.isEmpty { event.cwd = file.cwd }
                if let path = file.metadata["transcriptPath"] { event.metadata["transcriptPath"] = path }
                for (k, v) in native.metadata where k.hasPrefix("orca_") || ["host", "hostBundleID", "database"].contains(k) {
                    event.metadata[k] = v
                }
                if !event.phase.interactive && event.phase.active && !file.tool.isEmpty && file.phase.active && event.tool.isEmpty {
                    event.tool = file.tool
                    event.command = file.command
                }
                event.timestamp = max(file.timestamp, native.timestamp)
            } else if let hints = index[key] { event = Self.filling(native, from: hints) }
            if event.phase != .idle || !event.prompt.isEmpty || !event.message.isEmpty {
                merged[key] = event
            }
        }
        // A fork shares its parent's native tab even though it has its own rollout.
        // Never copy a parent's PID or its permission request into the child.
        for (key, child) in merged {
            guard let parentKey = child.parentKey, let parent = merged[parentKey], parent.metadata["orca_session_id"] != nil else { continue }
            for field in ["host", "hostBundleID", "orca_title", "orca_tab_id", "orca_session_id", "orca_workspace_id"] {
                merged[key]?.metadata[field] = parent.metadata[field]
            }
        }
        // Suppress a closed native tab even if its archived transcript remains on disk.
        closedOrca = closedOrca.filter { $0.value >= since }
        for (key, previous) in last where previous.metadata["orca_session_id"] != nil && orca[previous.parentKey ?? key] == nil {
            if closedOrca[key] == nil { closedOrca[key] = now }
        }
        for (key, closed) in closedOrca {
            if orca[merged[key]?.parentKey ?? key] != nil || (merged[key]?.timestamp ?? .distantPast) > closed { closedOrca.removeValue(forKey: key) }
            else { merged[key] = nil }
        }
        if inspectProcesses {
            if options.includeClaudeDesktop && options.includedAgents?.contains("claude-desktop") != false {
                for item in chat.update(now:now,since:since) { Self.update(item,in:&merged) }
            }
            registered.merge(into:&merged,now:now)
            processes.enrich(&merged, now: now, include: options.includedAgents, force: force)
        }
        var changes: [IslandEvent] = []
        for (key, var event) in merged {
            emptySince.removeValue(forKey: key)
            if !options.includeClaudeDesktop && event.metadata["hostBundleID"] == JumpHost.claude { continue }
            let localGoalDate = event.metadata["goalUpdatedAt"].flatMap(MonitorTime.parse) ?? .distantPast
            if let state = goals[key] {
                removedGoals[key] = nil
                if state.timestamp >= localGoalDate {
                    for (name, value) in state.metadata where name.hasPrefix("goal") { event.metadata[name] = value }
                    event.metadata["goalIndex"] = "true"
                    event.timestamp = max(event.timestamp,state.timestamp)
                }
            } else {
                if last[key]?.metadata["goalIndex"] == "true" { removedGoals[key] = now }
                if let cleared = removedGoals[key], localGoalDate <= cleared {
                    event.metadata["goal"] = ""
                    event.metadata["goalStatus"] = "cleared"
                    event.timestamp = max(event.timestamp,cleared)
                }
            }
            if event.phase.interactive {
                event.metadata["jumpOnly"] = "true"
                event.metadata["readOnly"] = "true"
            } else if event.metadata["jumpOnly"] != nil || event.metadata["readOnly"] != nil {
                event.metadata.removeValue(forKey: "jumpOnly")
                event.metadata.removeValue(forKey: "readOnly")
            }
            if event.timestamp > now.addingTimeInterval(60) { event.timestamp = now }
            if event.metadata["pid"] == nil && event.metadata["orca_session_id"] == nil &&
                (event.phase.active || event.isAttention) && now.timeIntervalSince(event.timestamp) > 60 * 45 {
                event.phase = .idle
                event.questions = []
                event.tool = ""
                event.command = ""
            }
            guard event != last[key] else { continue }
            trackedEvents[key] = event.phase == .ended ? nil : event
            let prior = last[key]
            last[key] = event
            // Rebuilding after a wake or a new account should not announce old completions.
            if !started || (prior == nil && now.timeIntervalSince(event.timestamp) > 20)
                || (prior?.phase == event.phase && prior?.message == event.message && prior?.questions == event.questions && prior?.metadata["goalStatus"] == event.metadata["goalStatus"]
                    && (event.phase.finished || event.isAttention)) {
                event.metadata["initial"] = "true"
            }
            changes.append(event)
        }
        for (key, previous) in last where merged[key] == nil {
            let grace = emptySince[key] ?? now
            emptySince[key] = grace
            guard now.timeIntervalSince(grace) >= 8 else { continue }
            let closed = previous.metadata["statusOnly"] == "true" || previous.metadata["source"] == "process" || previous.metadata["orca_session_id"] != nil ||
                previous.metadata["transcriptPath"].map { !FileManager.default.fileExists(atPath: $0) } == true
            if closed && previous.phase != .ended {
                var ended = previous
                ended.phase = .ended
                ended.timestamp = now
                ended.metadata["initial"] = "true"
                changes.append(ended)
            }
            trackedEvents[key] = nil
            last[key] = nil
            emptySince[key] = nil
        }
        started = true
        return changes.sorted { ($0.timestamp, $0.key) < ($1.timestamp, $1.key) }
    }

    private static func update(_ event: IslandEvent, in events: inout [String: IslandEvent]) {
        let key = event.key
        if let previous = events[key] {
            events[key] = previous.timestamp > event.timestamp ? filling(previous, from: event) : filling(event, from: previous)
        } else { events[key] = event }
    }

    private static func filling(_ primary: IslandEvent, from fallback: IslandEvent) -> IslandEvent {
        var result = primary
        if result.title.isEmpty { result.title = fallback.title }
        if result.model.isEmpty { result.model = fallback.model }
        if result.prompt.isEmpty { result.prompt = fallback.prompt }
        if result.cwd.isEmpty { result.cwd = fallback.cwd }
        if result.message.isEmpty, result.phase == fallback.phase { result.message = fallback.message }
        if result.questions.isEmpty, result.phase == .question { result.questions = fallback.questions }
        result.metadata = fallback.metadata.merging(result.metadata) { _, new in new }
        return result
    }
}

/// FSEvents coalesces high-frequency writes. We only react to transcript files and
/// known store names. A slow heartbeat handles dropped events, exits and drive changes.
private final class TranscriptWatcher {
    private final class Callback {
        let notify: (String, FSEventStreamEventFlags) -> Void
        init(_ notify: @escaping (String, FSEventStreamEventFlags) -> Void) { self.notify = notify }
    }
    private var stream: FSEventStreamRef?
    private let callback: Callback

    init?(roots: Set<URL>, queue: DispatchQueue, onChange: @escaping (String, FSEventStreamEventFlags) -> Void) {
        guard !roots.isEmpty else { return nil }
        callback = Callback(onChange)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<Callback>.fromOpaque(ptr).retain()
                return ptr
            }, release: { ptr in
                guard let ptr else { return }
                Unmanaged<Callback>.fromOpaque(ptr).release()
            }, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        // FSEvents watches recursively, so a database root already covers its sessions.
        var paths: [String] = []
        for path in roots.map(\.path).sorted() where !paths.contains(where: { path.hasPrefix($0 + "/") }) {
            paths.append(path)
        }
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, { _, raw, count, paths, flags, _ in
            guard let raw else { return }
            let callback = Unmanaged<Callback>.fromOpaque(raw).takeUnretainedValue()
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            for i in 0..<count {
                if flags[i] & MonitorChanges.dropped != 0 {
                    callback.notify("", flags[i])
                    break
                }
                guard let cstring = names[i] else { continue }
                callback.notify(String(cString: cstring), flags[i])
            }
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.18, flags) else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

/// Receives local changes on a serial utility queue. Callbacks are never invoked on the main thread.
/// The sink always receives a nil responder. Only the hook integration can answer a live request.
public final class SessionMonitor: @unchecked Sendable {
    private let home: URL
    private let root: URL
    private let options: SessionMonitorOptions
    private let queue = DispatchQueue(label: "local.island.session-monitor", qos: .utility)
    private let specific = DispatchSpecificKey<Bool>()
    private var sink: IslandSink?
    private var scanner: SessionScanner
    private var timer: DispatchSourceTimer?
    private var watcher: TranscriptWatcher?
    private var roots = Set<URL>()
    private var scheduled = false
    private var pending = MonitorChanges()
    private var generation: UInt64 = 0

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, root: URL = IslandPaths.root,
                options: SessionMonitorOptions = .init()) {
        self.home = home
        self.root = root
        self.options = options
        scanner = SessionScanner(home: home, root: root, options: options)
        queue.setSpecific(key: specific, value: true)
    }

    public func start(_ callback: @escaping IslandSink) {
        queue.async { [weak self] in
            guard let self else { return }
            self.invalidate()
            self.scanner = SessionScanner(home: self.home, root: self.root, options: self.options)
            self.sink = callback
            self.poll(rediscover: true)
            guard self.sink != nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 3, repeating: 4.0, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.poll(rediscover: false) }
            self.timer = timer
            timer.resume()
        }
    }

    public func stop() {
        if DispatchQueue.getSpecific(key: specific) == true { invalidate() }
        else { queue.sync { invalidate() } }
    }

    /// A one-shot report using the same pipeline, also useful in an isolated home directory.
    public func snapshot() async -> [IslandEvent] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if sink == nil {
                    _ = autoreleasepool { scanner.poll(rediscover: true) }
                } else { poll(rediscover: true) }
                continuation.resume(returning: scanner.trackedEvents.values.sorted { $0.timestamp > $1.timestamp })
            }
        }
    }

    public func refresh() {
        queue.async { [weak self] in self?.poll(rediscover: true) }
    }

    private func invalidate() {
        generation &+= 1
        sink = nil
        timer?.cancel()
        timer = nil
        watcher = nil
        roots.removeAll()
        scheduled = false
        pending = MonitorChanges()
    }

    private func request(path: String, flags: FSEventStreamEventFlags) {
        scanner.collect(path: path, flags: flags, into: &pending)
        guard !scheduled, !pending.isEmpty else { return }
        scheduled = true
        let current = generation
        queue.asyncAfter(deadline: .now() + .milliseconds(140)) { [weak self] in
            guard let self, current == self.generation else { return }
            self.scheduled = false
            guard !self.pending.isEmpty else { return }
            self.poll(rediscover: false, changes: self.pending)
        }
    }

    private func poll(rediscover: Bool, changes: MonitorChanges? = nil) {
        guard sink != nil else { return }
        // A heartbeat also covers every queued path. Cancel the redundant follow-up.
        let needsCatalog = pending.rediscover
        pending = MonitorChanges()
        let events = autoreleasepool { scanner.poll(rediscover: rediscover || needsCatalog, changes: changes) }
        if roots != scanner.observedRoots {
            roots = scanner.observedRoots
            watcher = TranscriptWatcher(roots: roots, queue: queue) { [weak self] in self?.request(path: $0, flags: $1) }
        }
        for event in events { sink?(event, nil) }
    }
}
