import Foundation
import AppKit
import ApplicationServices
import Darwin
import IslandCore

struct TmuxTarget: Equatable {
    let session: String
    let window: String
    let pane: String
    let paneTTY: String
    let clientTTY: String
    let clientPID: Int32
    let needsSwitch: Bool
    let active: Bool

    static func select(event: IslandEvent, panes: String, clients: String) -> TmuxTarget? {
        let metadata = event.metadata
        let wanted = metadata.firstValue("tmuxPane", "tmux_pane")
        let tty = metadata.firstValue("tty")
        let desiredSession = metadata.firstValue("tmuxSession", "tmux_session")
        let clientTTY = metadata.firstValue("tmux_client_tty", "tmuxClientTTY")
        guard wanted.matches(#"^%[0-9]{1,12}$"#) || TerminalNavigation.isTTY(tty) else { return nil }
        var matching = [[String]]()
        for line in panes.split(separator: "\n") {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 7, fields[0].matches(#"^%[0-9]+$"#), fields[1].matches(#"^\$[0-9]+$"#),
                  fields[2].matches(#"^@[0-9]+$"#), TerminalNavigation.isTTY(fields[3]),
                  (wanted.isEmpty || wanted == fields[0]), (tty.isEmpty || tty == fields[3]),
                  (desiredSession.isEmpty || desiredSession == fields[1] || desiredSession == fields[6]) else { continue }
            matching.append(fields)
        }
        guard matching.count == 1, let selected = matching.first else { return nil }
        let all = clients.split(separator: "\n").map { $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init) }
            .filter { $0.count == 3 && TerminalNavigation.isTTY($0[0]) && $0[1].matches(#"^\$[0-9]+$"#) }
        let choices = all.filter { clientTTY.isEmpty ? $0[1] == selected[1] : $0[0] == clientTTY }
        guard choices.count == 1, let client = choices.first, let pid = Int32(client[2]), pid > 1 else { return nil }
        return Self(session: selected[1], window: selected[2], pane: selected[0], paneTTY: selected[3],
                    clientTTY: client[0], clientPID: pid, needsSwitch: client[1] != selected[1],
                    active: client[1] == selected[1] && selected[4] == "1" && selected[5] == "1")
    }
}

enum TerminalNavigation {
    static func isTTY(_ tty: String) -> Bool {
        tty.matches(#"^/dev/(?:tty[a-zA-Z0-9]{1,12}|pts/[0-9]{1,8})$"#)
    }

    static func ownedSocket(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0"), path.utf8.count <= 1024 else { return false }
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == getuid()
    }

    static func resolveTmux(_ event: IslandEvent, activate: Bool, expected: TmuxTarget? = nil) -> TmuxTarget? {
        let meta = event.metadata
        guard meta.firstValue("remote").isEmpty, !meta.firstValue("tmuxPane", "tmux_pane", "tmux_socket").isEmpty,
              let command = MonitorCommand.executable(["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]) else { return nil }
        var prefix: [String] = []
        if let socket = meta.firstValue("tmux_socket", "tmuxSocket").nonEmpty {
            guard ownedSocket(socket) else { return nil }
            prefix = ["-S", socket]
        }
        func query(_ args: [String]) -> String? {
            guard let command = MonitorCommand.run(command, prefix + args, timeout: 0.8), command.status == 0 else { return nil }
            return String(data: command.output, encoding: .utf8)
        }
        guard let panes = query(["list-panes", "-a", "-F", "#{pane_id}|#{session_id}|#{window_id}|#{pane_tty}|#{window_active}|#{pane_active}|#{session_name}"]),
              let clients = query(["list-clients", "-F", "#{client_tty}|#{session_id}|#{client_pid}"]),
              let target = TmuxTarget.select(event: event, panes: panes, clients: clients) else { return nil }
        if let expected, target != expected { return nil }
        if activate && !target.active {
            // Session-, window- and pane-specific targets avoid selecting the same pane index in another window.
            var commands: [String] = []
            if target.needsSwitch { commands += ["switch-client", "-c", target.clientTTY, "-t", target.session, ";"] }
            commands += ["select-window", "-t", target.session + ":" + target.window, ";", "select-pane", "-t", target.pane]
            guard query(commands) != nil else { return nil }
        }
        return target
    }

    static func rexArguments(_ event: IslandEvent) -> [String]? {
        let block = event.metadata.firstValue("rex_block")
        let id = block.hasPrefix("block:") ? String(block.dropFirst(6)) : block
        guard UUID(uuidString:id) != nil else { return nil }
        var result = ["block","focus","block:" + id]
        let session = event.metadata.firstValue("rex_session")
        if !session.isEmpty {
            guard session.matches(#"^[A-Za-z0-9_][A-Za-z0-9.:-]{0,170}$"#) else { return nil }
            result += ["--session",session]
        }
        return result
    }

    static func rex(_ event: IslandEvent) -> Bool {
        guard let arguments = rexArguments(event), let command = MonitorCommand.executable([
            "/Applications/Rex.app/Contents/MacOS/rex", "/Applications/Rex.app/Contents/Resources/bin/rex",
            "/opt/homebrew/bin/rex", "/usr/local/bin/rex", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/rex").path
        ]) else { return false }
        return MonitorCommand.run(command, arguments)?.status == 0
    }

    static func orca(_ handle: String) -> Bool {
        guard handle.matches(#"^[A-Za-z0-9_:@./-]{4,512}$"#), !handle.hasPrefix("-"),
              let binary = MonitorCommand.executable(["/Applications/Orca.app/Contents/Resources/bin/orca", "/opt/homebrew/bin/orca", "/usr/local/bin/orca"]),
              let result = MonitorCommand.run(binary, ["terminal", "switch", "--terminal", handle, "--environment", "local", "--json"], timeout: 3),
              result.status == 0, let json = MonitorJSON.object(result.output) else { return false }
        return json.object("result").object("focus")["navigated"] as? Bool == true
    }

    static func wezterm(_ event: IslandEvent, activate: Bool) -> Bool {
        guard let binary = MonitorCommand.executable(["/Applications/WezTerm.app/Contents/MacOS/wezterm", "/opt/homebrew/bin/wezterm", "/usr/local/bin/wezterm"])
        else { return false }
        let id = event.metadata.firstValue("wezterm_pane", "weztermPane")
        let tty = event.metadata.firstValue("tty")
        guard id.matches(#"^\d{1,12}$"#) || isTTY(tty) else { return false }
        var env = [String: String]()
        if let socket = event.metadata["wezterm_unix_socket"] {
            guard ownedSocket(socket) else { return false }
            env["WEZTERM_UNIX_SOCKET"] = socket
        }
        guard let list = MonitorCommand.run(binary, ["cli", "list", "--format", "json"], timeout: 1.0, environment: env),
              list.status == 0, let targets = try? JSONSerialization.jsonObject(with: list.output) as? [Object] else { return false }
        let matches = targets.filter { item in
            guard let value = item.number("pane_id") else { return false }
            let path = item.string("tty_name", "tty")
            return (id.isEmpty || id == MonitorTime.integer(value)) && (tty.isEmpty || path == tty || (!id.isEmpty && path.isEmpty))
        }
        guard matches.count == 1, let pane = matches.first, let value = pane.number("pane_id") else { return false }
        if !activate { return pane["is_active"] as? Bool == true && pane["is_focused"] as? Bool == true }
        return MonitorCommand.run(binary, ["cli", "activate-pane", "--pane-id", MonitorTime.integer(value)], environment: env)?.status == 0
    }

    static func kitty(_ event: IslandEvent) -> Bool {
        let window = event.metadata.firstValue("kitty_window_id", "kittyWindowID")
        let address = event.metadata.firstValue("kitty_listen_on")
        guard window.matches(#"^\d{1,12}$"#), address.hasPrefix("unix:"), ownedSocket(String(address.dropFirst(5))),
              let binary = MonitorCommand.executable(["/Applications/kitty.app/Contents/MacOS/kitten", "/opt/homebrew/bin/kitten",
                                                     "/usr/local/bin/kitten", "/Applications/kitty.app/Contents/MacOS/kitty"]) else { return false }
        return MonitorCommand.run(binary, ["@", "--to", address, "focus-window", "--match", "id:" + window])?.status == 0
    }

    static func zellij(_ event: IslandEvent) -> Bool {
        let session = event.metadata.firstValue("zellij_session_name", "zellijSessionName")
        let pane = event.metadata.firstValue("zellij_pane_id", "zellijPaneID")
        guard session.matches(#"^[A-Za-z0-9][A-Za-z0-9_. -]{0,128}$"#), pane.matches(#"^(?:terminal_)?\d{1,12}$"#),
              let binary = MonitorCommand.executable(["/opt/homebrew/bin/zellij", "/usr/local/bin/zellij"]) else { return false }
        return MonitorCommand.run(binary, ["--session", session, "action", "focus-pane-id", pane])?.status == 0
    }

    static func herdr(_ event: IslandEvent) -> Bool {
        let pane = event.metadata.firstValue("herdr_pane_id")
        let socket = event.metadata.firstValue("herdr_socket_path")
        guard pane.matches(#"^w[0-9]+:p[0-9]+$"#), ownedSocket(socket),
              let binary = MonitorCommand.executable(["/opt/homebrew/bin/herdr", "/usr/local/bin/herdr", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/herdr").path]) else { return false }
        return MonitorCommand.run(binary, ["agent", "focus", pane], environment: ["HERDR_SOCKET_PATH": socket])?.status == 0
    }

    static func cmux(_ event: IslandEvent) -> Bool {
        let workspace = event.metadata.firstValue("cmux_workspace_id", "cmuxWorkspaceID")
        let surface = event.metadata.firstValue("cmux_surface_id", "cmuxSurfaceID")
        guard UUID(uuidString: surface) != nil || surface.matches(#"^surface:\d+$"#),
              let binary = MonitorCommand.executable(["/Applications/cmux.app/Contents/Resources/bin/cmux", "/opt/homebrew/bin/cmux", "/usr/local/bin/cmux"]) else { return false }
        var environment: [String: String] = [:]
        if let socket = event.metadata["cmux_socket_path"] {
            guard ownedSocket(socket) else { return false }
            environment["CMUX_SOCKET_PATH"] = socket
        }
        if !workspace.isEmpty {
            guard UUID(uuidString: workspace) != nil || workspace.matches(#"^workspace:\d+$"#),
                  MonitorCommand.run(binary, ["select-workspace", "--workspace", workspace], environment: environment)?.status == 0 else { return false }
        }
        return MonitorCommand.run(binary, ["focus-panel", "--panel", surface], environment: environment)?.status == 0
    }

    static func canAutomate(_ bundle: String) -> Bool {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundle)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr
    }

    static func hasNativeFocusCheck(_ event: IslandEvent, bundle: String) -> Bool {
        let metadata = event.metadata
        switch bundle {
        case JumpHost.terminal: return isTTY(metadata["tty"] ?? "")
        case JumpHost.iterm: return isTTY(metadata["tty"] ?? "") ||
            !metadata.firstValue("itermSessionID", "iterm_session_id", "term_session_id").isEmpty
        case JumpHost.ghostty: return !metadata.firstValue("ghostty_surface_id", "ghosttySurfaceID").isEmpty ||
            JumpHost.marker(for: event.sessionID) != nil
        case JumpHost.wezterm: return isTTY(metadata["tty"] ?? "") || !metadata.firstValue("wezterm_pane", "weztermPane").isEmpty
        case JumpHost.chrome, JumpHost.edge, JumpHost.brave, JumpHost.safari, JumpHost.arc:
            return !metadata.firstValue("url", "browser_url").isEmpty
        default: return false
        }
    }

    static func appleEvent(_ event: IslandEvent, bundle: String, activate: Bool) -> Bool {
        // Smart suppression never requests new Automation permission or brings a window forward.
        if !activate && !canAutomate(bundle) { return false }
        let script: String
        var args: [String] = [activate ? "focus" : "check"]
        let tty = event.metadata.firstValue("tty")
        switch bundle {
        case JumpHost.terminal:
            guard isTTY(tty) else { return false }
            script = terminalScript
            args.append(tty)
        case JumpHost.iterm:
            let full = event.metadata.firstValue("itermSessionID", "iterm_session_id", "term_session_id")
            let session = full.split(separator: ":").last.map(String.init) ?? ""
            guard isTTY(tty) || UUID(uuidString: session) != nil else { return false }
            script = iTermScript
            args += [isTTY(tty) ? tty : "", UUID(uuidString: session) != nil ? session : ""]
        case JumpHost.ghostty:
            let id = event.metadata.firstValue("ghostty_surface_id", "ghosttySurfaceID")
            let marker = JumpHost.marker(for: event.sessionID) ?? ""
            guard !id.isEmpty || !marker.isEmpty else { return false }
            script = ghosttyScript
            args += [id, marker, event.cwd]
        case JumpHost.chrome, JumpHost.edge, JumpHost.brave, JumpHost.safari, JumpHost.arc:
            let raw = event.metadata.firstValue("url", "browser_url")
            guard let url = URLComponents(string: raw), ["https", "http"].contains(url.scheme), url.host != nil,
                  url.user == nil, url.password == nil, raw.utf8.count <= 4096 else { return false }
            script = browserScript(bundle)
            args.append(raw)
        default: return false
        }
        guard !args.contains(where: { $0.contains("\0") || $0.utf8.count > 4096 }),
              let result = MonitorCommand.run(URL(fileURLWithPath: "/usr/bin/osascript"), ["-e", script, "--"] + args,
                                              timeout: activate ? 8 : 0.45), result.status == 0 else { return false }
        return String(data: result.output, encoding: .utf8)?.trimmed == "yes"
    }

    // All data goes through argv. No command or AppleScript source is formed from event data.
    static let terminalScript = """
    on run argv
        set focusNow to item 1 of argv is "focus"
        set wantedTTY to item 2 of argv
        tell application id "com.apple.Terminal"
            if (count of windows) is 0 then return "no"
            if not focusNow then
                if (tty of selected tab of front window) is wantedTTY then return "yes"
                return "no"
            end if
            repeat with win in windows
                repeat with theTab in tabs of win
                    if (tty of theTab) is wantedTTY then
                        set selected tab of win to theTab
                        set index of win to 1
                        activate
                        return "yes"
                    end if
                end repeat
            end repeat
        end tell
        return "no"
    end run
    """

    static let iTermScript = """
    on run argv
        set focusNow to item 1 of argv is "focus"
        set wantedTTY to item 2 of argv
        set wantedID to item 3 of argv
        tell application id "com.googlecode.iterm2"
            if (count of windows) is 0 then return "no"
            if not focusNow then
                set theSession to current session of current window
                if (wantedID is "" or (unique id of theSession) is wantedID) and (wantedTTY is "" or (tty of theSession) is wantedTTY) then return "yes"
                return "no"
            end if
            repeat with win in windows
                repeat with theTab in tabs of win
                    repeat with theSession in sessions of theTab
                        if (wantedID is "" or (unique id of theSession) is wantedID) and (wantedTTY is "" or (tty of theSession) is wantedTTY) then
                            select win
                            select theTab
                            select theSession
                            activate
                            return "yes"
                        end if
                    end repeat
                end repeat
            end repeat
        end tell
        return "no"
    end run
    """

    static let ghosttyScript = """
    on run argv
        set focusNow to item 1 of argv is "focus"
        set wantedID to item 2 of argv
        set marker to item 3 of argv
        set folder to item 4 of argv
        tell application id "com.mitchellh.ghostty"
            if (count of windows) is 0 then return "no"
            if not focusNow then
                set currentTerm to focused terminal of selected tab of front window
                if wantedID is not "" then
                    if (id of currentTerm) is wantedID then return "yes"
                    return "no"
                end if
                if marker is not "" and (name of currentTerm) contains marker then return "yes"
                return "no"
            end if
            set hits to {}
            set cwdHits to {}
            repeat with term in terminals
                if wantedID is not "" and (id of term) is wantedID then
                    focus term
                    return "yes"
                end if
                if wantedID is "" and marker is not "" and (name of term) contains marker then set end of hits to contents of term
                if wantedID is "" and folder is not "" and (working directory of term) is folder then set end of cwdHits to contents of term
            end repeat
            if (count of hits) is 1 then
                focus (item 1 of hits)
                return "yes"
            else if (count of hits) is 0 and (count of cwdHits) is 1 then
                focus (item 1 of cwdHits)
                return "yes"
            end if
        end tell
        return "no"
    end run
    """

    private static func browserScript(_ bundle: String) -> String {
        // Called only with the fixed browser identifiers in the switch above.
        let safari = bundle == JumpHost.safari
        let active = safari ? "current tab" : "active tab"
        let selection = safari ? "set current tab of win to theTab" : "set active tab index of win to idx"
        return """
        on run argv
            set focusNow to item 1 of argv is "focus"
            set wantedURL to item 2 of argv
            tell application id "\(bundle)"
                if (count of windows) is 0 then return "no"
                if not focusNow then
                    if (URL of \(active) of front window) is wantedURL then return "yes"
                    return "no"
                end if
                repeat with win in windows
                    set idx to 0
                    repeat with theTab in tabs of win
                        set idx to idx + 1
                        if (URL of theTab) is wantedURL then
                            \(selection)
                            set index of win to 1
                            activate
                            return "yes"
                        end if
                    end repeat
                end repeat
            end tell
            return "no"
        end run
        """
    }
}
