import Foundation
import IslandCore
import Darwin

/// Darwin's process APIs avoid shelling out to ps/lsof or collecting arguments and environments.
struct ProcessIdentity: Hashable, Sendable {
    let pid: Int32
    let parent: Int32
    let started: UInt64   // microseconds since epoch, for PID-reuse checks
    let name: String
    let device: UInt32
    let uid: uid_t

    var startDate: Date { Date(timeIntervalSince1970: Double(started) / 1_000_000) }
    var startedMS: String { String(started / 1000) }
    var tty: String {
        guard device > 0, device != UInt32.max else { return "" }
        var buffer = [CChar](repeating: 0, count: 256)
        guard devname_r(Int32(bitPattern: device), S_IFCHR, &buffer, Int32(buffer.count)) != nil else { return "" }
        let name = String(cString: buffer)
        return name.hasPrefix("tty") ? "/dev/" + name : ""
    }

    init(pid: Int32, parent: Int32, started: UInt64, name: String, device: UInt32 = 0, uid: uid_t = getuid()) {
        self.pid = pid
        self.parent = parent
        self.started = started
        self.name = name
        self.device = device
        self.uid = uid
    }

    static func get(_ pid: Int32) -> Self? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let bytes = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes,
              info.pbi_pid == pid, info.pbi_uid == getuid(), info.pbi_ruid == getuid(),
              info.pbi_status != SZOMB, info.pbi_flags & UInt32(PROC_FLAG_INEXIT) == 0 else { return nil }
        let name = cString(info.pbi_name).nonEmpty ?? cString(info.pbi_comm)
        return ProcessIdentity(pid: pid, parent: Int32(info.pbi_ppid),
                               started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                               name: name, device: info.e_tdev)
    }

    static func all() -> [Int32: ProcessIdentity] {
        let suggested = Int(proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0))
        let count = min(100_000, max(128, suggested / MemoryLayout<Int32>.stride + 128))
        var pids = [Int32](repeating: 0, count: count)
        let bytes = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_UID_ONLY), getuid(), $0.baseAddress, Int32($0.count)) }
        guard bytes > 0 else { return [:] }
        var result: [Int32: ProcessIdentity] = [:]
        for pid in pids.prefix(Int(bytes) / MemoryLayout<Int32>.stride) {
            if let info = get(pid) { result[pid] = info }
        }
        return result
    }

    var executable: String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let bytes = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        return bytes > 0 ? String(cString: buffer) : ""
    }

    var cwd: String {
        var info = proc_vnodepathinfo()
        let bytes = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, bytes) == bytes else { return "" }
        return Self.cString(info.pvi_cdir.vip_path)
    }

    private static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private func descriptors(_ kind: Int32) -> [Int32] {
        let bytes = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))
        guard bytes > 0 else { return [] }
        let size = MemoryLayout<proc_fdinfo>.stride
        let count = min(4096, bytes / size + 24)
        var values = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let actual = values.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard actual > 0 else { return [] }
        return values.prefix(Int(actual) / size).compactMap { $0.proc_fdtype == UInt32(kind) ? $0.proc_fd : nil }
    }

    /// Restrict file matching to transcript inodes already in the local catalog.
    func openTranscripts(_ candidates: [UInt64: URL]) -> Set<URL> {
        guard !candidates.isEmpty else { return [] }
        var result = Set<URL>()
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for fd in descriptors(PROX_FDTYPE_VNODE).prefix(256) {
            guard proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
                  let expected = candidates[info.pvip.vip_vi.vi_stat.vst_ino],
                  expected.path == Self.cString(info.pvip.vip_path) else { continue }
            result.insert(expected)
        }
        return result
    }

    /// Only TCP listeners bound to a loopback or wildcard address are actionable here.
    func listeners() -> [Int: String] {
        var result: [Int: String] = [:]
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        for fd in descriptors(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { continue }
            let socket = info.psi
            guard socket.soi_kind == SOCKINFO_TCP, socket.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let data = socket.soi_proto.pri_tcp.tcpsi_ini
            let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: data.insi_lport)))
            guard (1...65535).contains(port) else { continue }
            if socket.soi_family == AF_INET {
                let address = UInt32(bigEndian: data.insi_laddr.ina_46.i46a_addr4.s_addr)
                guard address == 0 || address >> 24 == 127 else { continue }
                let value = address == 0 ? UInt32(0x7F00_0001) : address
                result[port] = [24, 16, 8, 0].map { String((value >> $0) & 0xff) }.joined(separator: ".")
            } else if socket.soi_family == AF_INET6 {
                let address = data.insi_laddr.ina_6
                let isLocal = withUnsafeBytes(of: address) { bytes in
                    bytes.count == 16 && bytes.prefix(15).allSatisfy { $0 == 0 } && (bytes[15] == 0 || bytes[15] == 1)
                }
                if isLocal && result[port] == nil { result[port] = "[::1]" }
            }
        }
        return result
    }

    func ancestors(in table: [Int32: Self]) -> [Self] {
        var chain: [Self] = []
        var cursor = self
        var visited: Set<Int32> = [pid]
        while chain.count < 32, let ancestor = table[cursor.parent], ancestor.started <= cursor.started,
              visited.insert(ancestor.pid).inserted {
            chain.append(ancestor)
            cursor = ancestor
        }
        return chain
    }

    var agent: String? {
        let value = name.lowercased()
        if value.hasPrefix("codex-aarch64-") || value.hasPrefix("codex-x86_64-") { return "codex" }
        switch value {
        case "claude", "claude-code": return "claude"
        case "cursor-agent", "cursor-cli": return "cursor"
        case "gemini", "gemini-cli": return "gemini"
        case "codex", "codex-cli": return "codex"
        case "opencode", "opencode-cli": return "opencode"
        case "dsh", "dsh-tui": return "dsh"
        case "hermes", "hermes-agent": return "hermes"
        case "agy", "antigravity-cli": return "antigravity"
        case "copilot", "github-copilot": return "copilot"
        case "kiro-cli", "kiro-cli-chat": return "kiro"
        case "qwen", "qwen-code": return "qwen"
        case "workbuddy ai", "workbuddyai": return "workbuddy"
        case "qwen work", "qwenworkcn", "千问办公": return "qwenwork"
        case "doubaowork", "doubao work", "豆包工作": return "doubaowork"
        case "trae-cn", "trae cn", "trae-cli", "trae-solo", "trae-solo-cn": return "trae"
        case "windsurf", "windsurf-cli": return "windsurf"
        case "kimi code", "kimicode", "kimi-code": return "kimicode"
        case "kimi", "kimi-cli": return "kimicode"
        case "amp", "zcode", "mimocode", "droid", "devin", "qoder", "qodercn", "qoderwork",
             "qwenwork", "grok", "deepseek", "codebuddy", "workbuddy", "pi", "openclaw", "trae": return value
        case "qodercli": return "qoder"
        case "omp", "ohmypi": return "ohmypi"
        case "vibe", "mistral-vibe": return "mistralvibe"
        default: return nil
        }
    }

    var likelyRuntime: Bool {
        let name = name.lowercased()
        return name == "node" || name == "bun" || name == "python" || name.hasPrefix("python3") || name == "deno"
    }

    func verifiedStart(for event: IslandEvent) -> Bool {
        guard pid > 1, event.metadata["remote"]?.isEmpty != false, uid == getuid(),
              let text = event.metadata["pid"], Int32(text) == pid else { return false }
        if let reported = event.metadata["pidStartedMS"], let start = Double(reported) {
            return abs(start - Double(started) / 1000) <= 5
        }
        return startDate <= event.timestamp.addingTimeInterval(1)
    }
}

struct ProcessIndex {
    /// Keep only the matches and standalone CLI candidates between process scans.
    /// The full process table, ancestor walks and descriptor lists are scan-local.
    private struct Binding {
        let process: ProcessIdentity
        let tty: String
        let cwd: String
        let host: (String, String)?

        func apply(to event: inout IslandEvent) {
            event.metadata["pid"] = String(process.pid)
            event.metadata["ppid"] = String(process.parent)
            event.metadata["pidStartedMS"] = process.startedMS
            event.metadata.put("tty", tty)
            if let host {
                event.metadata["host"] = host.0
                event.metadata["hostBundleID"] = host.1
            }
            if event.cwd.isEmpty { event.cwd = cwd }
        }
    }

    private var matched: [String: Binding] = [:]
    private var standalone: [IslandEvent] = []
    private var seenProcessIDs: [String: Date] = [:]
    private var refreshed = Date.distantPast

    mutating func enrich(_ events: inout [String: IslandEvent], now: Date, include: Set<String>?, force: Bool,
                         snapshot: () -> [Int32: ProcessIdentity] = ProcessIdentity.all) {
        let elapsed = now.timeIntervalSince(refreshed)
        if force || elapsed >= 9 || (elapsed >= 4 && events.values.contains(where: {
            $0.phase.active && $0.metadata["remote"] == nil && $0.metadata["pid"] == nil && matched[$0.key] == nil
        })) {
            refresh(events, processes: snapshot(), include: include)
            refreshed = now
        }
        for (key, binding) in matched {
            guard var event = events[key], event.metadata["remote"] == nil else { continue }
            // A new native binding can arrive before the next process scan.
            if event.metadata["pid"] != nil && !binding.process.verifiedStart(for: event) { continue }
            binding.apply(to: &event)
            events[key] = event
        }
        var nextIDs: [String: Date] = [:]
        for event in standalone {
            guard !events.values.contains(where: { existing in
                existing.agent == event.agent && (existing.metadata["tty"] == event.metadata["tty"]
                    || existing.metadata["pid"] == event.metadata["pid"]
                    || (existing.cwd == event.cwd && existing.timestamp >= event.timestamp.addingTimeInterval(-3)))
            }) else { continue }
            let seen = seenProcessIDs[event.key] ?? now
            nextIDs[event.key] = seen
            // A new CLI typically creates its real transcript a moment after it starts.
            if now.timeIntervalSince(seen) >= 3 || now.timeIntervalSince(event.timestamp) > 10 { events[event.key] = event }
        }
        seenProcessIDs = nextIDs
    }

    private mutating func refresh(_ events: [String: IslandEvent], processes: [Int32: ProcessIdentity], include: Set<String>?) {
        matched.removeAll(keepingCapacity: true)
        standalone.removeAll(keepingCapacity: true)
        let local = events.values.filter { $0.metadata["remote"] == nil }
        var matches: [String: ProcessIdentity] = [:]
        var byInode: [UInt64: URL] = [:]
        var byPath: [String: String] = [:]
        for event in local {
            if let pid = Int32(event.metadata["pid"] ?? ""), let process = processes[pid], process.verifiedStart(for: event) {
                matches[event.key] = process
                continue
            }
            if let path = event.metadata["transcriptPath"], path.hasSuffix(".jsonl") || path.hasSuffix(".zstd") || path.hasSuffix(".jsonl.zst") {
                let url = URL(fileURLWithPath: path, isDirectory: false)
                if let stamp = FileStamp(url) {
                    byInode[stamp.inode] = url
                    byPath[path] = event.key
                }
            }
        }
        let terminals = processes.values.filter { $0.device != 0 && $0.device != UInt32.max && ($0.agent != nil || $0.likelyRuntime) }
        if !byInode.isEmpty {
            for proc in terminals {
                for path in proc.openTranscripts(byInode) {
                    guard let key = byPath[path.path], matches[key] == nil else { continue }
                    matches[key] = proc
                }
            }
        }
        let agents = terminals.compactMap { proc in proc.agent.map { (proc, $0) } }
        var directories: [Int32: String] = [:]
        func directory(_ process: ProcessIdentity) -> String {
            if let existing = directories[process.pid] { return existing }
            let path = process.cwd
            directories[process.pid] = path
            return path
        }
        var used = Set(matches.values.map(\.pid))
        for (proc, agent) in agents where !used.contains(proc.pid) {
            let cwd = directory(proc)
            guard !cwd.isEmpty, !agents.contains(where: { $0.0.pid != proc.pid && $0.1 == agent && directory($0.0) == cwd }) else { continue }
            let candidates = local.filter { $0.agent == agent && $0.cwd == cwd && $0.parentKey == nil && $0.timestamp >= proc.startDate.addingTimeInterval(-2) && $0.metadata["hostBundleID"] == nil }
            if candidates.count == 1, let event = candidates.first, matches[event.key] == nil {
                matches[event.key] = proc
                used.insert(proc.pid)
            }
        }
        var bindings: [Int32: Binding] = [:]
        func binding(_ process: ProcessIdentity) -> Binding {
            if let existing = bindings[process.pid] { return existing }
            let host = Self.host(process, in: processes)
            let result = Binding(process: process, tty: process.tty, cwd: directory(process), host: host)
            bindings[process.pid] = result
            return result
        }
        for (key, process) in matches { matched[key] = binding(process) }
        for (process, agent) in agents where !used.contains(process.pid) && include?.contains(agent) != false {
            guard !process.ancestors(in: processes).contains(where: { $0.agent == agent }) else { continue }
            let attrs = binding(process)
            guard !attrs.tty.isEmpty, attrs.host != nil else { continue }
            let id = "process-\(process.pid)-\(process.started)"
            var event = IslandEvent(agent: agent, sessionID: id, phase: .idle, timestamp: process.startDate,
                                    cwd: attrs.cwd, metadata: ["source": "process"])
            attrs.apply(to: &event)
            standalone.append(event)
        }
    }

    private static func host(_ proc: ProcessIdentity, in processes: [Int32: ProcessIdentity]) -> (String, String)? {
        for parent in proc.ancestors(in: processes) {
            let path = parent.executable
            if let range = path.range(of: ".app/Contents/") {
                let url = URL(fileURLWithPath: String(path[..<range.lowerBound]) + ".app", isDirectory: true)
                if let id = Bundle(url: url)?.bundleIdentifier {
                    return (url.deletingPathExtension().lastPathComponent, id)
                }
            }
        }
        return nil
    }
}
