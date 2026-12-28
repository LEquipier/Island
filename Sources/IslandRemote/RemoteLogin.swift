import Darwin
import Foundation
import IslandCore
import IslandIntegrations

/// An opt-in terminal launch binds one random SSH marker to a local terminal.
/// The remote process can echo a marker but cannot supply a local PID, TTY,
/// app URL or command. Markers expire with the specific ssh process.
public enum RemoteLogin {
    private static let keys: [String: String] = [
        "hostBundleID": "localHostBundleID", "tty": "localTTY", "tmuxPane": "localTmuxPane",
        "orca_terminal_handle": "localOrcaHandle", "itermSessionID": "localITermSessionID",
        "cmux_workspace_id": "localCmuxWorkspace", "cmux_surface_id": "localCmuxSurface",
        "wezterm_pane": "localWezPane", "ghostty_surface_id": "localGhosttySurface",
        "tmux_socket": "localMuxSocket", "zellij_session_name": "localZellijSession",
        "zellij_pane_id": "localZellijPane",
    ]
    struct Mark: Codable {
        let id: UUID
        let host: UUID
        let pid: Int32
        let start: UInt64
        let attributes: [String: String]
    }
    private static func directory(_ root: URL, create: Bool) throws -> URL {
        let folder = root.appendingPathComponent("ssh", isDirectory: true)
        if create {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        for entry in [root, folder] {
            var st = stat()
            guard lstat(entry.path, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFDIR,
                st.st_mode & 0o022 == 0
            else { throw RemoteIssue("Invalid Island SSH directory") }
        }
        return folder
    }
    private static func save<T: Encodable>(_ item: T, name: String, root: URL) throws {
        let folder = try directory(root, create: true)
        let path = folder.appendingPathComponent(name)
        let data = try JSONEncoder().encode(item)
        try data.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
    private static func load<T: Decodable>(_ type: T.Type, name: String, root: URL) throws -> T {
        let path = try directory(root, create: false).appendingPathComponent(name)
        let fd = open(path.path, O_NOFOLLOW | O_CLOEXEC | O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { throw RemoteIssue("No SSH registration") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o077 == 0,
            st.st_size > 0, st.st_size < 262144, let data = try handle.read(upToCount: Int(st.st_size))
        else { throw RemoteIssue("Invalid SSH registration") }
        return try JSONDecoder().decode(type, from: data)
    }
    private static func processStart(_ pid: Int32) -> UInt64? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let length = Int32(MemoryLayout<proc_bsdinfo>.size)
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, length) == length, info.pbi_uid == getuid(),
            proc_pidpath(pid, &buf, UInt32(buf.count)) > 0, String(cString: buf) == "/usr/bin/ssh"
        else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }
    static func persist(_ hosts: [RemoteHost], root: URL) throws {
        let items = hosts.filter { $0.configured && $0.container == nil }
        try save(items, name: "hosts.json", root: root)
    }
    static func attributes(mark: String?, host: RemoteHost, root: URL) -> [String: String] {
        guard let mark, let token = UUID(uuidString: mark),
            let info = try? load(Mark.self, name: token.uuidString + ".json", root: root),
            info.host == host.id, info.id == token, info.start == processStart(info.pid)
        else { return [:] }
        var result = [String: String]()
        for (key, local) in keys {
            if let value = info.attributes[key], value.utf8.count <= 256 { result[local] = value }
        }
        result["localPID"] = String(info.pid)
        return result
    }
    static func arguments(_ host: RemoteHost, token: UUID) throws -> [String] {
        try host.validate()
        guard host.container == nil, host.configured else { throw RemoteIssue("SSH host not configured") }
        var args = ["-t", "-o", "ForwardAgent=no"]
        if host.port > 0 { args += ["-p", String(host.port)] }
        if !host.identity.isEmpty { args += ["-i", (host.identity as NSString).expandingTildeInPath] }
        if !host.proxy.isEmpty { args += ["-J", host.proxy] }
        args += ["--", host.address, "export ISLAND_TERMINAL_ID=\(token.uuidString); exec \"$SHELL\" -l"]
        return args
    }
    public static func run(arguments: [String], root: URL = IslandPaths.root) -> Int32 {
        do {
            if arguments.isEmpty || arguments == ["--help"] {
                print("island ssh list\nisland ssh <host UUID | alias>")
                return 0
            }
            let hosts = try load([RemoteHost].self, name: "hosts.json", root: root)
            if arguments == ["list"] {
                for h in hosts { print("\(h.id.uuidString)\t\(h.label)\t\(h.address)") }
                return 0
            }
            guard arguments.count == 1, isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
                throw RemoteIssue(rt("请在交互式终端中运行 island ssh。", "Run island ssh in an interactive terminal."))
            }
            let raw = arguments[0]
            let available = hosts.filter {
                $0.id.uuidString.lowercased() == raw.lowercased() || $0.label == raw || $0.address == raw
            }
            guard available.count == 1, let selected = available.first else {
                throw RemoteIssue(
                    rt("未匹配到唯一主机。运行 island ssh list 查看。", "Use island ssh list and choose a unique host."))
            }
            let id = UUID()
            var meta = TerminalHints.capture(ProcessInfo.processInfo.environment).filter { keys[$0.key] != nil }
            if let dev = ttyname(STDIN_FILENO) { meta["tty"] = String(cString: dev) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = try self.arguments(selected, token: id)
            p.standardInput = FileHandle.standardInput
            p.standardOutput = FileHandle.standardOutput
            p.standardError = FileHandle.standardError
            try p.run()
            defer {
                if let folder = try? directory(root, create: false) {
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent(id.uuidString + ".json"))
                }
            }
            if let started = processStart(p.processIdentifier) {
                let data = Mark(id: id, host: selected.id, pid: p.processIdentifier, start: started, attributes: meta)
                try? save(data, name: id.uuidString + ".json", root: root)
            }
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            FileHandle.standardError.write(Data(("Island SSH: " + error.localizedDescription + "\n").utf8))
            return 1
        }
    }
}
