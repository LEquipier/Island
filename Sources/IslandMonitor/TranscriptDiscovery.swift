import Foundation
import IslandCore

struct TranscriptFile: Hashable {
    let agent: String
    let url: URL
    let id: String
    var parentID: String = ""
    var baseDirectory: String = ""
    var project: String = ""

    var isCompressed: Bool { ["zstd", "zst"].contains(url.pathExtension) }
    var isObject: Bool { url.pathExtension == "json" }
}

/// Keeps only a bounded initial prefix/tail and a byte offset. An unterminated line is
/// retried on the next write. Large binary/image/tool-result records are skipped in place.
struct TranscriptCursor {
    let file: TranscriptFile
    private(set) var stamp: FileStamp?
    private var record: SessionRecord
    private var offset: Int64 = 0
    private var remainder = Data()
    private var discardThroughNewline = false
    private(set) var bytesRead = 0
    private var completeDocument = false
    private var waitingMarker: Date?

    var waitingMarkerChanged: Bool {
        file.agent == "claude" && file.isObject && file.waitingMarker(cliID: record.event.sessionID) != waitingMarker
    }
    private static let maxLine = 1_572_864
    private static let maxRead = 2_097_152

    init(_ file: TranscriptFile) {
        self.file = file
        record = Self.fresh(file)
    }

    private static func fresh(_ file: TranscriptFile) -> SessionRecord {
        var record = SessionRecord(agent: file.agent, id: file.id)
        record.event.cwd = file.baseDirectory
        record.event.metadata.put("parentID", file.parentID)
        record.event.metadata.put("project", file.project)
        if let name = DesktopSource.transcriptHost(file) { DesktopSource.label(&record.event, host:name) }
        if file.agent == "kimi" || file.agent == "kimicode" {
            let folder = file.url.deletingLastPathComponent()
            let root = ["agents","subagents"].contains(folder.deletingLastPathComponent().lastPathComponent)
                ? folder.deletingLastPathComponent().deletingLastPathComponent() : folder
            if file.agent == "kimicode", !file.url.path.contains("/server/events/") {
                let id = file.parentID.isEmpty ? file.id : file.parentID
                let prefix = id.hasPrefix("session_") ? id : "session_" + id
                let journal = root.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("server/events").appendingPathComponent(prefix + ".jsonl")
                if FileStamp(journal)?.owner == getuid() {
                    DesktopSource.label(&record.event,host:"Kimi Code")
                    record.event.metadata["desktop_session_id"] = id
                }
            }
            if !file.url.path.contains("/server/events/"),
               let data = LocalFile.read(root.appendingPathComponent("state.json"), limit: 524288),
               let values = MonitorJSON.object(data) {
                record.event.cwd = values.string("workDir","cwd","workspace","workspacePath","projectPath")
                if file.parentID.isEmpty { record.title(values.string("title")) }
                record.event.model = values.string("model","modelId")
            }
        }
        return record
    }

    // Building a snapshot serializes file lists, children, token rates and goals.
    // Reuse it for subsequent heartbeats until the parser consumes more data.
    private(set) var event: IslandEvent?

    private func snapshot(_ stamp: FileStamp) -> IslandEvent? {
        var result = record.snapshot(modified: stamp.modified)
        result?.metadata["transcriptPath"] = file.url.path
        result?.metadata.removeValue(forKey: "declaredID")
        return result
    }

    mutating func refresh(_ stamp: FileStamp, force: Bool = false) {
        bytesRead = 0
        guard stamp.owner == getuid(), stamp.size > 0, stamp != self.stamp || force else { return }
        defer {
            if self.stamp == stamp { event = snapshot(stamp) }
        }
        if file.isCompressed {
            guard stamp.size <= 10 * 1024 * 1024,
                  let zstd = MonitorCommand.executable(["/usr/bin/zstd", "/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"]),
                  let result = MonitorCommand.run(zstd, ["-q", "-c", "-d", "--", file.url.path], timeout: 1.5, limit: 12 * 1024 * 1024),
                  !result.output.isEmpty else { return }
            reset()
            parseLines(result.output, fallback: stamp.modified, final: true)
            bytesRead = result.output.count
            self.stamp = stamp
            return
        }
        if file.isObject {
            guard let data = LocalFile.read(file.url, limit: 12 * 1024 * 1024, stamp: stamp), let doc = MonitorJSON.object(data) else { return }
            reset()
            if file.agent == "claude" && file.id.hasPrefix("local_") {
                waitingMarker = file.waitingMarker(cliID: doc.string("cliSessionId", "lastAssistantCliSessionId"))
                record.claudeDesktop(doc, file: file, modified: stamp.modified, marker: waitingMarker)
            } else {
                record.consume(doc, defaultDate: stamp.modified)
                for row in doc.objects("messages").suffix(250) { record.consume(row, defaultDate: stamp.modified) }
            }
            bytesRead = data.count
            self.stamp = stamp
            return
        }
        guard let handle = LocalFile.openRead(file.url, stamp: stamp) else { return }
        defer { try? handle.close() }
        let replaced = self.stamp?.inode != stamp.inode || stamp.size < offset || stamp.size == offset || completeDocument
        if replaced || force || file.agent == "windsurf" { reset() }
        do {
            if offset == 0, stamp.size > Self.maxRead {
                var data = try handle.read(upToCount: 262_144) ?? Data()
                if data.firstIndex(of: 10) == nil, let rest = try handle.read(upToCount: Self.maxLine - data.count) { data.append(rest) }
                bytesRead += data.count
                // Header carries session id, cwd and origin, even for very large histories.
                parseLines(data, fallback: stamp.modified, final: false)
                offset = Int64(data.count)
            }
            if stamp.size - offset > Self.maxRead {
                offset = stamp.size - Int64(Self.maxRead)
                discardThroughNewline = true
                remainder.removeAll(keepingCapacity: false)
            }
            try handle.seek(toOffset: UInt64(offset))
            let count = Int(min(stamp.size - offset, Int64(Self.maxRead)))
            if count > 0, let data = try handle.read(upToCount: count) {
                bytesRead += data.count
                parseLines(data, fallback: stamp.modified, final: false)
                offset += Int64(data.count)
            }
            if offset == stamp.size {
                self.stamp = stamp
                // Some producers replace a single JSON object without a trailing newline.
                // Decode a complete one, but retain partial writes untouched.
                if !remainder.isEmpty, remainder.last == 125, let object = MonitorJSON.object(remainder) {
                    record.consume(object, defaultDate: stamp.modified)
                    remainder = Data()
                    completeDocument = true
                }
            }
        } catch { /* transient rotation, retry on next write */ }
    }

    private mutating func reset() {
        offset = 0
        remainder.removeAll(keepingCapacity: false)
        discardThroughNewline = false
        completeDocument = false
        record = Self.fresh(file)
    }

    private mutating func consumeLine(_ line: Data, fallback: Date) {
        // Codex stores complete tool output and large model state. Recognize its compact,
        // ordered JSON prefix so those data never need to be materialized as dictionaries.
        // Any nonstandard formatting falls through to the ordinary JSON decoder.
        if file.agent == "codex", line.count > 1024, line.last == 125 {
            let header = String(decoding: line.prefix(240), as: UTF8.self)
            if header.hasPrefix(#"{"timestamp":""#), let split = header.range(of: #"","type":""#) {
                let rest = header[split.upperBound...]
                if rest.hasPrefix(#"event_msg","payload":{"type":"item_completed","#) ||
                   rest.hasPrefix(#"world_state","payload":"#) ||
                   rest.hasPrefix(#"response_item","payload":{"type":"reasoning","#) ||
                   rest.hasPrefix(#"response_item","payload":{"type":"additional_tools","#) { return }
                if rest.hasPrefix(#"response_item","payload":{"type":"function_call_output","#) ||
                   rest.hasPrefix(#"response_item","payload":{"type":"custom_tool_call_output","#) {
                    let timestamp = String(header[..<split.lowerBound].dropFirst(14))
                    record.finishTool(at: MonitorTime.parse(timestamp) ?? fallback)
                    return
                }
            }
        }
        if let object = MonitorJSON.object(line) { record.consume(object, defaultDate: fallback) }
    }

    private mutating func parseLines(_ bytes: Data, fallback: Date, final: Bool) {
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let newline = bytes[start...].firstIndex(of: 10)
            let end = newline ?? bytes.endIndex
            if !discardThroughNewline {
                if remainder.count + end - start <= Self.maxLine {
                    if newline != nil || final {
                        let line: Data
                        if remainder.isEmpty { line = bytes[start..<end] }
                        else { remainder.append(bytes[start..<end]); line = remainder }
                        consumeLine(line, fallback: fallback)
                    } else {
                        remainder.append(bytes[start..<end])
                    }
                } else {
                    remainder = Data()
                    discardThroughNewline = true
                }
            }
            if newline == nil { break }
            remainder.removeAll(keepingCapacity: false)
            discardThroughNewline = false
            start = end + 1
        }
    }
}

struct TranscriptCatalog {
    let home: URL
    let root: URL
    let customHomes: [String: [URL]]
    let agents: Set<String>?
    let includeClaudeDesktop: Bool
    private(set) var files: [URL: (TranscriptFile, FileStamp)] = [:]
    private(set) var stores = Set<DatabaseFeed>()
    private(set) var roots = Set<URL>()
    private var visited = Set<String>()
    private var configurations = Set<String>()
    private var since = Date.distantPast
    private var now = Date()

    init(home: URL, root: URL, customHomes: [String: [URL]], agents: Set<String>?, includeClaudeDesktop: Bool = true) {
        self.home = home
        self.root = root
        self.customHomes = customHomes
        self.agents = agents
        self.includeClaudeDesktop = includeClaudeDesktop
    }

    mutating func discover(since: Date, now: Date) {
        self.since = since
        self.now = now
        files.removeAll(keepingCapacity: true)
        stores.removeAll(keepingCapacity: true)
        roots.removeAll(keepingCapacity: true)
        visited.removeAll(keepingCapacity: true)
        configurations.removeAll(keepingCapacity: true)
        let orca = home.appendingPathComponent("Library/Application Support/orca")
        register(.orca, at: orca.appendingPathComponent("agent-session-domain.db"))
        let standard: [String: [String]] = [
            "codex": [".codex"], "claude": [".claude"], "cursor": [".cursor"],
            "gemini": [".gemini"], "copilot": [".copilot"], "qwen": [".qwen"],
            "pi": [".pi/agent"], "ohmypi": [".omp/agent", ".omp"], "openclaw": [".openclaw"],
            "dsh": [".dsh"], "hermes": [".hermes"], "opencode": [".local/share/opencode"],
            "kimi": [".kimi"], "kimicode": [".kimi-code"], "droid": [".factory"],
            "qoder": [".qoder",".qoder-cn"], "codebuddy": [".codebuddy"], "zcode": [".zcode"],
            "workbuddy": [".workbuddy",".workbuddy-ai"], "qwenwork": [".qwenwork",".qwenworkcn",".qoderworkcn"],
            "qoderwork": [".qoderwork"], "trae": [".trae",".trae-cn"], "windsurf": [".windsurf",".codeium/windsurf"],
            "doubaowork": [".doubaowork",".doubao"], "mimocode":[".mimocode"]
        ]
        for (agent, paths) in standard {
            for path in paths { scan(agent, at: home.appendingPathComponent(path)) }
        }
        if home.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL {
            let environment = ProcessInfo.processInfo.environment
            for (agent, key) in [("kimicode", "KIMI_CODE_HOME"), ("workbuddy","WORKBUDDY_CONFIG_DIR"), ("workbuddy","WORKBUDDY_HOME"), ("workbuddy","WORKBUDDY_AI_HOME"), ("codex", "CODEX_HOME"), ("claude", "CLAUDE_CONFIG_DIR"), ("hermes", "HERMES_HOME"),
                                 ("gemini", "GEMINI_CLI_HOME"), ("dsh", "DSH_HOME"), ("copilot", "COPILOT_HOME")] {
                if let path = environment[key], path.hasPrefix("/") {
                    scan(agent, at: URL(fileURLWithPath: path, isDirectory: true))
                }
            }
        }
        discoverDesktopApps()
        for account in LocalFile.directories(orca.appendingPathComponent("codex-accounts")).prefix(40) {
            scan("codex", at: account.appendingPathComponent("home"))
        }
        for account in LocalFile.directories(orca.appendingPathComponent("claude-profiles")).prefix(40) {
            scan("claude", at: account)
            scan("claude", at: account.appendingPathComponent("home"))
        }
        for agent in ["hermes", "dsh"] {
            for profile in LocalFile.directories(home.appendingPathComponent(".\(agent)/profiles")).prefix(48) {
                scan(agent, at: profile)
            }
        }
        for (agent, homes) in customHomes where standard[agent] != nil {
            for directory in homes.prefix(48) { scan(agent, at: directory) }
        }
        if let data = LocalFile.read(root.appendingPathComponent("monitor-roots.json"), limit: 65_536),
           let paths = try? JSONDecoder().decode([String: [String]].self, from: data) {
            for (agent, folders) in paths where standard[agent] != nil {
                for folder in folders.prefix(48) where folder.hasPrefix("/") || folder.hasPrefix("~/") {
                    let url = folder.hasPrefix("~/") ? home.appendingPathComponent(String(folder.dropFirst(2))) : URL(fileURLWithPath: folder)
                    scan(agent, at: url)
                }
            }
        }
        if LocalFile.exists(root) { roots.insert(root) }
        // Observe only the specific database directories we consume. Neither the home
        // folder nor the entire Library is ever passed to FSEvents.
    }

    mutating func takeCandidates(limit: Int) -> [TranscriptFile] {
        defer { files.removeAll() }
        return files.values.sorted { $0.1.modified > $1.1.modified }.prefix(limit).map(\.0)
    }

    mutating func addIndexedRollout(_ event: IslandEvent) {
        guard event.agent == "codex", let path = event.metadata["transcriptPath"], path.hasPrefix("/"),
              path.hasSuffix(".jsonl") || path.hasSuffix(".jsonl.zst") else { return }
        let candidate = URL(fileURLWithPath: path, isDirectory: false)
        guard files[candidate] == nil else { return }
        let url = candidate.resolvingSymlinksInPath()
        guard url.lastPathComponent.hasPrefix("rollout-"),
              roots.contains(where: { $0.lastPathComponent == "sessions" && url.path.hasPrefix($0.path + "/") }) else { return }
        insert("codex", url, id: event.sessionID)
    }

    private mutating func register(_ kind: DatabaseFeed.Kind, at url: URL) {
        let file = url.resolvingSymlinksInPath()
        guard let stamp = FileStamp(file), stamp.owner == getuid() else { return }
        stores.insert(DatabaseFeed(kind: kind, file: file))
        roots.insert(file.deletingLastPathComponent())
    }

    private mutating func scan(_ agent: String, at config: URL) {
        guard agents?.contains(agent) != false, LocalFile.exists(config) else { return }
        let config = config.resolvingSymlinksInPath()
        guard configurations.insert(agent + ":" + config.path).inserted else { return }
        let child: String
        switch agent {
        case "codex":
            for file in LocalFile.children(config) where file.pathExtension == "sqlite" {
                let name = file.lastPathComponent
                if name.matches(#"^goals_[0-9]+\.sqlite$"#) { register(.goals, at: file) }
                else if name.matches(#"^state_[0-9]+\.sqlite$"#) { register(.codex, at: file) }
            }
            child = "sessions"
        case "hermes":
            register(.hermes, at: config.appendingPathComponent("state.db"))
            child = "sessions"
        case "opencode":
            register(.opencode, at: config.appendingPathComponent("opencode.db"))
            return
        case "qwenwork":
            register(.qwenwork, at: config.appendingPathComponent(".harness/flash-cli/qwenwork/qwenwork.db"))
            child = "projects"
        case "workbuddy":
            register(.workbuddy, at:config.appendingPathComponent("workbuddy.db"))
            child = "projects"
        case "claude", "cursor", "zcode", "codebuddy", "qoder", "qoderwork", "mimocode":
            child = "projects"
        case "doubaowork": scanDoubao(config); return
        case "windsurf": child = "transcripts"
        case "trae": scanTrae(config); return
        case "kimicode":
            let journal = config.appendingPathComponent("server/events")
            if LocalFile.exists(journal) {
                roots.insert(journal)
                for record in LocalFile.children(journal) where record.lastPathComponent.hasPrefix("session_") && record.pathExtension == "jsonl" {
                    insert(agent,record,id:record.deletingPathExtension().lastPathComponent)
                }
            }
            child = "sessions"
        case "gemini", "qwen": child = "tmp"
        case "copilot": child = "session-state"
        case "openclaw": child = "agents"
        default: child = "sessions"
        }
        let directory = config.appendingPathComponent(child).resolvingSymlinksInPath()
        guard LocalFile.exists(directory), visited.insert(agent + ":" + directory.path).inserted else { return }
        roots.insert(directory)
        switch agent {
        case "codex":
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let span = min(15, 1 + Int(max(0, now.timeIntervalSince(since)) / 86400))
            for day in 0...span {
                guard let stamp = calendar.date(byAdding: .day, value: -day, to: now) else { continue }
                let date = calendar.dateComponents([.year, .month, .day], from: stamp)
                let relative = String(format: "%04d/%02d/%02d", date.year!, date.month!, date.day!)
                for file in LocalFile.children(directory.appendingPathComponent(relative)) where file.lastPathComponent.hasPrefix("rollout-") && (file.pathExtension == "jsonl" || file.lastPathComponent.hasSuffix(".jsonl.zst")) {
                    let stem = file.lastPathComponent.components(separatedBy: ".jsonl").first ?? ""
                    let suffix = String(stem.suffix(36))
                    insert(agent, file, id: UUID(uuidString: suffix) == nil ? stem : suffix)
                }
            }
        case "claude", "zcode", "codebuddy", "qoder", "workbuddy", "qwenwork", "qoderwork", "mimocode":
            for project in LocalFile.directories(directory).prefix(800) {
                for file in LocalFile.children(project) where file.pathExtension == "jsonl" {
                    let id = file.deletingPathExtension().lastPathComponent
                    insert(agent, file, id: id)
                    if files[file] != nil {
                        let subagents = project.appendingPathComponent(id).appendingPathComponent("subagents")
                        for sub in LocalFile.children(subagents) where sub.pathExtension == "jsonl" {
                            insert(agent, sub, id: sub.deletingPathExtension().lastPathComponent, parent: id)
                        }
                    }
                }
            }
        case "kimi", "kimicode":
            for project in LocalFile.directories(directory).prefix(500) {
                for session in LocalFile.directories(project).prefix(500) {
                    let id = session.lastPathComponent
                    let wire = session.appendingPathComponent("wire.jsonl")
                    if FileStamp(wire) != nil { insert(agent,wire,id:id) }
                    else { insert(agent,session.appendingPathComponent("context.jsonl"),id:id) }
                    for container in ["agents","subagents"] {
                        for directory in LocalFile.directories(session.appendingPathComponent(container)).prefix(72) {
                            let key = directory.lastPathComponent
                            let main = key == "main"
                            let wire = directory.appendingPathComponent("wire.jsonl")
                            let file = FileStamp(wire) != nil ? wire : directory.appendingPathComponent("context.jsonl")
                            insert(agent,file,id:main ? id : id + ":" + key,parent:main ? "" : id)
                        }
                    }
                }
            }
        case "windsurf":
            for item in LocalFile.children(directory) where item.pathExtension == "jsonl" {
                insert(agent,item,id:item.deletingPathExtension().lastPathComponent)
            }
        case "cursor":
            for project in LocalFile.directories(directory).prefix(500) {
                let folder = project.appendingPathComponent("agent-transcripts")
                for item in LocalFile.children(folder) {
                    if item.pathExtension == "jsonl" {
                        insert(agent, item, id: item.deletingPathExtension().lastPathComponent)
                    } else if UUID(uuidString: item.lastPathComponent) != nil {
                        insert(agent, item.appendingPathComponent(item.lastPathComponent + ".jsonl"), id: item.lastPathComponent)
                    }
                }
            }
        case "gemini", "qwen":
            for project in LocalFile.directories(directory).prefix(500) {
                let rootURL = project.appendingPathComponent(".project_root")
                let projectRoot = LocalFile.read(rootURL, limit: 4096).flatMap { String(data: $0, encoding: .utf8)?.trimmed } ?? ""
                for file in LocalFile.children(project.appendingPathComponent("chats")) where ["json", "jsonl"].contains(file.pathExtension) && file.lastPathComponent.hasPrefix("session-") {
                    insert(agent, file, id: file.deletingPathExtension().lastPathComponent, cwd: projectRoot.hasPrefix("/") ? projectRoot : "")
                }
            }
        case "copilot":
            for folder in LocalFile.directories(directory).prefix(500) {
                insert(agent, folder.appendingPathComponent("events.jsonl"), id: folder.lastPathComponent)
            }
        case "openclaw":
            for folder in LocalFile.directories(directory).prefix(160) {
                for file in LocalFile.children(folder.appendingPathComponent("sessions")) where file.pathExtension == "jsonl" {
                    insert(agent, file, id: file.deletingPathExtension().lastPathComponent)
                }
            }
        default:
            var folders = [directory]
            for depth in 0...2 {
                var next: [URL] = []
                for folder in folders.prefix(600) {
                    let children = LocalFile.children(folder)
                    for file in children {
                        let name = file.lastPathComponent
                        guard !["sessions.json", "metadata.json", "index.json", "config.json", "settings.json", "auth.json", "credentials.json", "tokens.json"].contains(name) else { continue }
                        if file.pathExtension == "jsonl" || (file.pathExtension == "json" && ["hermes", "kimi", "kimicode"].contains(agent))
                            || (agent == "dsh" && ["zstd", "zst"].contains(file.pathExtension)) {
                            let id = ["events.jsonl", "context.jsonl", "session.jsonl"].contains(name) ? folder.lastPathComponent : file.deletingPathExtension().lastPathComponent
                            insert(agent, file, id: id)
                        }
                    }
                    if depth < 2 { next.append(contentsOf: children.filter(LocalFile.ownedDirectory)) }
                }
                folders = next
            }
        }
    }

    private mutating func discoverDesktopApps() {
        let support = home.appendingPathComponent("Library/Application Support")
        if agents?.contains("antigravity") != false {
            for app in ["antigravity","antigravity-cli","antigravity-ide"] {
                register(.antigravity,at:home.appendingPathComponent(".gemini").appendingPathComponent(app).appendingPathComponent("conversation_summaries.db"))
            }
        }
        if agents?.contains("qwenwork") != false || agents?.contains("qoderwork") != false {
            for app in ["QwenWorkCN","QwenWork","QoderWork","QoderWork CN"] {
                register(.qwenDesktop,at:support.appendingPathComponent(app).appendingPathComponent("data/agents.db"))
            }
        }
        if agents?.contains("mimocode") != false {
            register(.mimocode,at:home.appendingPathComponent(".local/share/mimocode/mimocode.db"))
            register(.mimocode,at:support.appendingPathComponent("mimocode/data/mimocode.db"))
            if home.standardizedFileURL == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL,
               let base = ProcessInfo.processInfo.environment["MIMOCODE_HOME"], base.hasPrefix("/") {
                register(.mimocode,at:URL(fileURLWithPath:base).appendingPathComponent("data/mimocode.db"))
            }
        }
        if includeClaudeDesktop && agents?.contains("claude") != false {
            for leaf in ["claude-code-sessions","local-agent-mode-sessions"] {
                let sessions = support.appendingPathComponent("Claude").appendingPathComponent(leaf)
                guard LocalFile.exists(sessions) else { continue }
                roots.insert(sessions)
                for account in LocalFile.directories(sessions).prefix(32) where account.lastPathComponent != "skills-plugin" {
                    for org in LocalFile.directories(account).prefix(32) {
                        for file in LocalFile.children(org) where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                            insert("claude",file,id:file.deletingPathExtension().lastPathComponent)
                        }
                    }
                }
            }
        }
        if agents?.contains("doubaowork") != false {
            for folder in ["DoubaoWork","Doubao","doubaowork"] {
                let profiles = support.appendingPathComponent(folder)
                for profile in LocalFile.directories(profiles).prefix(64) where profile.lastPathComponent == "Default" || profile.lastPathComponent.hasPrefix("Profile ") {
                    for app in [".doubaowork",".doubao"] { scanDoubao(profile.appendingPathComponent(app)) }
                }
            }
        }
    }

    private mutating func scanDoubao(_ base: URL) {
        let directory = base.appendingPathComponent("agent_mode/workspace/.sessions")
        guard LocalFile.exists(directory) else { return }
        roots.insert(directory)
        for session in LocalFile.directories(directory).prefix(800) {
            let id = session.lastPathComponent
            insert("doubaowork",session.appendingPathComponent("trajectory.jsonl"),id:id)
            for subagent in LocalFile.directories(session.appendingPathComponent("agents")).prefix(48) {
                let child = subagent.lastPathComponent
                insert("doubaowork",subagent.appendingPathComponent("trajectory.jsonl"),
                       id:child == "main" ? id : id + ":" + child,parent:child == "main" ? "" : id)
            }
        }
    }

    private mutating func scanTrae(_ config: URL) {
        let memory = config.appendingPathComponent("memory/projects")
        if LocalFile.exists(memory) {
            roots.insert(memory)
            for project in LocalFile.directories(memory).prefix(500) {
                for folder in [project] + LocalFile.directories(project).prefix(120) {
                    for item in LocalFile.children(folder) where item.lastPathComponent.hasPrefix("session_memory_") && item.pathExtension == "jsonl" {
                        let key = String(item.deletingPathExtension().lastPathComponent.dropFirst("session_memory_".count))
                        insert("trae",item,id:key)
                    }
                }
            }
        }
        let cli = config.appendingPathComponent("cli/sessions")
        if LocalFile.exists(cli) {
            roots.insert(cli)
            let calendar = Calendar(identifier:.gregorian)
            for i in 0...min(15,1+Int(max(0,now.timeIntervalSince(since))/86400)) {
                guard let day = calendar.date(byAdding:.day,value:-i,to:now) else { continue }
                let pieces = calendar.dateComponents([.year,.month,.day],from:day)
                let date = String(format:"%04d/%02d/%02d",pieces.year!,pieces.month!,pieces.day!)
                for item in LocalFile.children(cli.appendingPathComponent(date)) where item.lastPathComponent.hasPrefix("rollout-") && item.pathExtension == "jsonl" {
                    insert("trae",item,id:String(item.deletingPathExtension().lastPathComponent.suffix(36)))
                }
            }
        }
    }

    private mutating func insert(_ agent: String, _ file: URL, id: String, parent: String = "", cwd: String = "") {
        guard files[file] == nil, let stamp = FileStamp(file), stamp.owner == getuid(), stamp.size > 0,
              stamp.modified >= since, !id.isEmpty else { return }
        let candidate = TranscriptFile(agent: agent, url: file, id: id, parentID: parent, baseDirectory: cwd)
        files[file] = (candidate, stamp)
    }
}
