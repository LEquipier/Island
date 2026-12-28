import AppKit
import ApplicationServices
import Foundation
import IslandCore

extension DesktopRequestMonitor {
    /// A status-only chat observation cannot authorize a desktop interaction.
    /// It carries no tool input and never has a responder.
    static func observesDesktopChat(_ event: IslandEvent) -> Bool {
        event.agent == "claude-desktop" && event.metadata["statusOnly"] == "true"
    }
}

struct ClaudeChatObservation {
    let id: String
    let title: String
    let running: Bool
    let ready: Bool
    let pid: Int32

    static func conversationID(_ raw: String) -> String? {
        guard let url = URLComponents(string: raw), url.host?.lowercased() == "claude.ai",
              ["https","claude"].contains(url.scheme?.lowercased() ?? ""), url.user == nil,
              url.password == nil, url.port == nil else { return nil }
        let pieces = url.path.split(separator:"/")
        guard pieces.count == 2, pieces[0] == "chat", let uuid = UUID(uuidString:String(pieces[1])) else { return nil }
        return uuid.uuidString.lowercased()
    }

    func update(_ prior: IslandEvent?, at now: Date) -> IslandEvent {
        let same = prior?.sessionID == id ? prior : nil
        var event = same ?? IslandEvent(agent:"claude-desktop",sessionID:id,phase:.idle,timestamp:now)
        let status: IslandPhase
        if running { status = .working }
        else if ready && (same?.phase == .working || same?.phase == .completed) { status = .completed }
        else if ready { status = .idle }
        else { status = same?.phase ?? .idle }
        if status != event.phase { event.timestamp = now }
        event.phase = status
        if !title.isEmpty { event.title = MonitorText.clean(title,max:200) }
        event.metadata = ["source":"log", "host":"Claude", "hostBundleID":JumpHost.claude,
                          "hostPID":String(pid), "conversationID":id, "claudeMode":"chat", "statusOnly":"true", "readOnly":"true"]
        return event
    }
}

/// Reads a focused Claude Chat's public URL, window title and the labels of Stop/Send
/// controls only. Never requests Accessibility, turns it on for Electron, reads a text
/// input, parses a chat body, or loads the app's browser profile.
struct ClaudeChatPresence {
    private var lastCheck = Date.distantPast
    private var chats: [String: IslandEvent] = [:]

    mutating func update(now: Date, since: Date) -> [IslandEvent] {
        if now.timeIntervalSince(lastCheck) < 2 { return Array(chats.values) }
        lastCheck = now
        if !chats.isEmpty {
            chats = chats.filter { _, event in
                guard event.timestamp >= since, let pid = Int32(event.metadata["hostPID"] ?? ""),
                      let app = NSRunningApplication(processIdentifier:pid) else { return false }
                return !app.isTerminated && app.bundleIdentifier == JumpHost.claude
            }
        }
        if let entry = Self.focused() {
            let event = entry.update(chats[entry.id],at:now)
            chats[entry.id] = event
        }
        return Array(chats.values)
    }

    private static func focused() -> ClaudeChatObservation? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == JumpHost.claude,
              AXIsProcessTrusted(), DesktopRequestMonitor.signedHost(app.processIdentifier, bundle:JumpHost.claude) else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.075)
        guard let window = child(root,"AXFocusedWindow"), !CFEqual(window,root) else { return nil }
        var candidate = documentID(window)
        var current = child(root,"AXFocusedUIElement")
        for _ in 0..<20 where candidate == nil {
            guard let node = current, !CFEqual(window,node) else { break }
            if string(node,"AXRole") == "AXWebArea" { candidate = documentID(node) }
            current = child(node,"AXParent")
        }
        guard let id = candidate else { return nil }
        let deadline = DispatchTime.now() + 0.14
        let title = string(window,"AXTitle")
        var nodes = [window]
        var seen = Set<AXUIElement>()
        var cursor = 0
        var running = false
        var ready = false
        let send: Set<String> = ["send message","send","send reply","发送消息","发送","傳送","傳送訊息"]
        let stop: Set<String> = ["stop response","stop generating","stop generating response","停止生成","停止回复","停止回覆","停止產生"]
        while cursor < nodes.count && cursor < 450 && DispatchTime.now() < deadline {
            let node = nodes[cursor]
            cursor += 1
            guard seen.insert(node).inserted else { continue }
            let role = string(node,"AXRole")
            if role == "AXButton" {
                let label = (string(node,"AXTitle").nonEmpty ?? string(node,"AXDescription")).trimmed.lowercased()
                if stop.contains(label) { running = true; break }
                if send.contains(label) { ready = true }
                continue
            }
            guard ["AXWindow","AXSplitGroup","AXGroup","AXWebArea","AXScrollArea","AXTabGroup"].contains(role) else { continue }
            var array: CFArray?
            if AXUIElementCopyAttributeValues(node,kAXChildrenAttribute as CFString,0,100,&array) == .success,
               let children = array as? [AXUIElement] { nodes.append(contentsOf:children) }
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return nil }
        return ClaudeChatObservation(id:id,title:title,running:running,ready:ready,pid:app.processIdentifier)
    }

    private static func documentID(_ value: AXUIElement) -> String? {
        for key in ["AXDocument","AXURL"] {
            if let id = ClaudeChatObservation.conversationID(string(value,key)) { return id }
        }
        return nil
    }

    private static func child(_ node:AXUIElement,_ key:String) -> AXUIElement? {
        var item:CFTypeRef?
        guard AXUIElementCopyAttributeValue(node,key as CFString,&item) == .success, let item,
              CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
        return (item as! AXUIElement)
    }

    private static func string(_ node:AXUIElement,_ key:String) -> String {
        var item:CFTypeRef?
        guard AXUIElementCopyAttributeValue(node,key as CFString,&item) == .success else { return "" }
        return (item as? URL)?.absoluteString ?? item as? String ?? ""
    }
}

/// Some CLI launchers report the exact session-to-process binding. The registry
/// decoder deliberately has no properties for auth fields, endpoints or environment.
struct RegisteredProcesses {
    struct Record: Decodable {
        var sessionId: String
        var pid: Int32
        var cwd: String?
        var lastHeartbeat: Double?
    }
    let root: URL
    private var refreshed = Date.distantPast
    private var table: [String: (process: ProcessIdentity, tty: String)] = [:]
    private var records: [URL: (FileStamp, Record)] = [:]

    init(home: URL) { root = home }

    mutating func merge(into events: inout [String:IslandEvent], now: Date) {
        if now.timeIntervalSince(refreshed) >= 5 {
            refreshed = now
            var candidates = [String:[ProcessIdentity]]()
            var current: [URL: (FileStamp, Record)] = [:]
            for (agent,folder) in [("claude",".claude"), ("workbuddy",".workbuddy"), ("workbuddy",".workbuddy-ai"), ("codebuddy",".codebuddy")] {
                let dir = root.appendingPathComponent(folder).appendingPathComponent("sessions")
                for file in LocalFile.children(dir).prefix(160) where file.pathExtension == "json" {
                    guard let pid = Int32(file.deletingPathExtension().lastPathComponent),pid > 1,
                          let stamp = FileStamp(file), stamp.owner == getuid(),
                          now.timeIntervalSince(stamp.modified) <= 180 else { continue }
                    let entry: Record
                    if let prior = records[file], prior.0 == stamp {
                        entry = prior.1
                    } else {
                        guard let data = LocalFile.read(file, limit: 32_768, stamp: stamp),
                              let decoded = try? JSONDecoder().decode(Record.self, from: data),
                              decoded.pid == pid else { continue }
                        entry = decoded
                    }
                    if let time = entry.lastHeartbeat.flatMap(MonitorTime.date), abs(now.timeIntervalSince(time)) > 180 { continue }
                    let key = agent + ":" + entry.sessionId
                    guard let event = events[key],event.metadata["remote"] == nil else { continue }
                    if let cwd = entry.cwd, !event.cwd.isEmpty && cwd != event.cwd { continue }
                    // Cache only the decoded file. Validate process identity on each refresh.
                    guard let process = ProcessIdentity.get(pid), process.agent == agent || process.likelyRuntime,
                          process.startDate <= stamp.modified.addingTimeInterval(1) else { continue }
                    current[file] = (stamp, entry)
                    candidates[key,default:[]].append(process)
                }
            }
            records = current
            table = candidates.compactMapValues { entries in
                guard Set(entries).count == 1, let process = entries.first else { return nil }
                return (process, process.tty)
            }
        }
        for (key, entry) in table {
            guard var event = events[key], event.metadata["remote"] == nil, event.metadata["pid"] == nil else { continue }
            event.metadata["pid"] = String(entry.process.pid)
            event.metadata["pidStartedMS"] = entry.process.startedMS
            event.metadata["ppid"] = String(entry.process.parent)
            event.metadata.put("tty", entry.tty)
            events[key] = event
        }
    }
}
