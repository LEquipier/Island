import Darwin
import Foundation

/// Only terminal identifiers cross the socket. Never send the complete
/// environment, process command line or shell history to the app.
public enum TerminalHints {
    public static func capture(_ env: [String: String]) -> [String: String] {
        guard !env.isEmpty else { return [:] } // SSH callers provide their own hints.
        let keys = [
            "__CFBundleIdentifier": "bundle_id", "TERM_PROGRAM": "term_program",
            "TERM_SESSION_ID": "term_session_id", "ITERM_SESSION_ID": "iterm_session_id",
            "GHOSTTY_SURFACE_ID": "ghostty_surface_id", "WEZTERM_PANE": "wezterm_pane",
            "KITTY_WINDOW_ID": "kitty_window_id", "CMUX_WORKSPACE_ID": "cmux_workspace_id",
            "CMUX_SURFACE_ID": "cmux_surface_id", "ORCA_TERMINAL_HANDLE": "orca_terminal_handle",
            "ORCA_SESSION_ID": "orca_session_id", "WARP_TERMINAL_SESSION_ID": "warp_terminal_session_id",
            "OTTY_PANE_ID": "otty_pane_id", "HERDR_PANE_ID":"herdr_pane_id", "HERDR_TAB_ID":"herdr_tab_id",
            "HERDR_WORKSPACE_ID":"herdr_workspace_id", "WARP_SESSION_ID":"warp_session_id",
            "ZELLIJ_SESSION_NAME": "zellij_session_name", "ZELLIJ_PANE_ID": "zellij_pane_id",
            "TMUX_PANE": "tmux_pane", "TMUX_SESSION": "tmuxSession", "TMUX_CLIENT_TTY": "tmux_client_tty"
        ]
        var out: [String:String] = [:]
        for (key, name) in keys {
            guard let value = env[key], value.utf8.count <= 256, !value.hasPrefix("-"),
                  HookText.matches(value, #"\A[A-Za-z0-9_\-:+./%@ $=,]+\z"#) else { continue }
            out[name] = value
        }
        for key in ["REX_BLOCK","REX_SESSION","REX_WINDOW"] {
            guard let id = env[key], HookText.matches(id,#"\A[A-Za-z0-9_][A-Za-z0-9._:-]{0,179}\z"#),
                  HookText.redact(id) == id else { continue }
            out[key.lowercased()] = id
        }
        if let id = env["ORCA_AGENT_SESSION_ID"], out["orca_session_id"] == nil, id.utf8.count <= 128,
           HookText.matches(id,#"\A[a-zA-Z0-9_-]+\z"#) { out["orca_session_id"] = id }
        if let id = env["WARP_TERMINAL_SESSION_UUID"], out["warp_terminal_session_id"] == nil, (UUID(uuidString:id) != nil || HookText.matches(id,#"\A[0-9a-fA-F]{32}\z"#)) {
            out["warp_terminal_session_id"] = id
        }
        let sockets = ["KITTY_LISTEN_ON":"kitty_listen_on","WEZTERM_UNIX_SOCKET":"wezterm_unix_socket",
                       "CMUX_SOCKET_PATH":"cmux_socket_path","OTTY_SOCKET":"otty_socket","HERDR_SOCKET_PATH":"herdr_socket_path"]
        for (key,name) in sockets {
            guard let value = env[key], value.utf8.count <= 256, !value.contains(".."),
                  value.hasPrefix(key == "KITTY_LISTEN_ON" ? "unix:/" : "/"),
                  HookText.matches(value,#"\A[a-zA-Z0-9_./@:+ -]+\z"#) else { continue }
            out[name] = value
        }
        if let value = env["TMUX"]?.split(separator: ",", maxSplits: 1).first.map(String.init),
           value.hasPrefix("/"), value.utf8.count < 256, !value.contains(".."),
           HookText.matches(value, #"\A/[A-Za-z0-9_. /@+-]+\z"#) {
            out["tmux_socket"] = value
        }
        if let tty = env["TTY"], HookText.matches(tty, #"\A/dev/tty[A-Za-z0-9]+\z"#) { out["tty"] = tty }
        let hostPIDs = parentChain()
        if let agent = hostPIDs.first(where: { !["sh","bash","zsh","fish","env","dash","nu","tcsh"].contains($0.name) }) ?? hostPIDs.first {
            out["pid"] = String(agent.pid)
            out["ppid"] = String(agent.ppid)
            out["pidStartedMS"] = String(agent.startedMS)
        }
        out["tty"] = out["tty"] ?? hostPIDs.compactMap(\.tty).first
        if out["bundle_id"] == nil, let app = hostPIDs.compactMap(\.app).first {
            out["bundle_id"] = Bundle(url: app)?.bundleIdentifier
            out["host"] = app.deletingPathExtension().lastPathComponent
        }
        if let value = out["bundle_id"], !HookText.matches(value, #"\A[a-zA-Z0-9.-]+\z"#) {
            out.removeValue(forKey:"bundle_id")
        }
        out["hostBundleID"] = out["bundle_id"]
        out["terminal"] = out["term_program"]
        out["itermSessionID"] = out["iterm_session_id"]
        out["tmuxPane"] = out["tmux_pane"]
        return out
    }

    private struct Parent {
        var pid: Int32
        var ppid: Int32
        var startedMS: UInt64
        var name: String
        var tty: String?
        var app: URL?
    }

    private static func parentChain() -> [Parent] {
        var parents: [Parent] = []
        var pid = getppid()
        var buffer = [CChar](repeating: 0, count: 4096)
        for _ in 0..<12 where pid > 1 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == geteuid(), info.pbi_ppid <= Int32.max else { break }
            var tty: String?
            if info.e_tdev != UInt32.max,
               devname_r(dev_t(bitPattern: info.e_tdev), S_IFCHR, &buffer, Int32(buffer.count)) != nil {
                let name = String(cString: buffer)
                if HookText.matches(name, #"\Atty[A-Za-z0-9]+\z"#) { tty = "/dev/" + name }
            }
            let hasPath = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0
            let path = hasPath ? String(cString: buffer) : ""
            let app = path.range(of: ".app/Contents/").map { URL(fileURLWithPath: String(path[..<$0.lowerBound]) + ".app") }
            parents.append(Parent(pid: pid, ppid: Int32(info.pbi_ppid), startedMS: info.pbi_start_tvsec * 1000 + info.pbi_start_tvusec / 1000, name: (path as NSString).lastPathComponent, tty: tty, app: app))
            if app != nil { break }
            pid = Int32(info.pbi_ppid)
        }
        return parents
    }
}
