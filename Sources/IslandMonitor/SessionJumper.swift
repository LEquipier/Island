import Foundation
import AppKit
import ApplicationServices
import IslandCore

public struct JumpResult: Equatable, Sendable {
    public let success: Bool
    /// True when the target was selected. URL dispatch alone cannot confirm selection.
    public let exact: Bool
    public let message: String
    public let route: String

    public init(success: Bool, exact: Bool, message: String, route: String = "") {
        self.success = success
        self.exact = exact
        self.message = message
        self.route = route
    }

    static func targeted(_ route: String) -> Self {
        Self(success: true, exact: true, message: "", route: route)
    }

    static func dispatched(_ name: String, route: String) -> Self {
        Self(success: true, exact: false,
             message: IslandText.t("已向 \(name) 发送定位请求，尚未确认选中的会话。",
                                   "Navigation was sent to \(name). The selected session could not be verified."),
             route: route)
    }

    static func partial(_ name: String, route: String = "activate") -> Self {
        Self(success: true, exact: false,
             message: IslandText.t("已切换到 \(name)，未能唯一定位会话。", "Switched to \(name). Could not identify a unique session."),
             route: route)
    }

    static var unavailable: Self { Self(success: false, exact: false, message: IslandText.t("找不到对应的应用或终端。", "No matching app or terminal is running.")) }
}

struct JumpPreferences: Codable, Equatable, Sendable {
    var accessibility = true
    var automation = true
    var extensions = true
    var customRules = true
    var multiplexers = true
    var warpTabs = true

    static func load(root: URL) -> Self {
        guard let data = LocalFile.read(root.appendingPathComponent("jump-settings.json"), limit: 8192),
              let object = MonitorJSON.object(data) else { return Self() }
        var result = Self()
        result.accessibility = object["accessibility"] as? Bool ?? result.accessibility
        result.automation = object["automation"] as? Bool ?? result.automation
        result.extensions = object["extensions"] as? Bool ?? result.extensions
        result.customRules = object["customRules"] as? Bool ?? result.customRules
        result.multiplexers = object["multiplexers"] as? Bool ?? result.multiplexers
        result.warpTabs = object["warpTabs"] as? Bool ?? result.warpTabs
        return result
    }

    static func save<T: Encodable>(_ value: T, root: URL, file: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = root.appendingPathComponent(file)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: target, options: [.atomic])
    }
}

private struct JumpDestination: Sendable {
    let bundle: String
    let pid: Int32
    let name: String
    let applicationURL: URL
}

public struct SessionJumper: Sendable {
    public let root: URL
    public let home: URL
    public init(root: URL = IslandPaths.root, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.root = root
        self.home = home
    }

    /// Does not change permissions, activate apps or alter terminal selection.
    /// A bundle match by itself is never treated as proof that a particular session is active.
    public func isFrontmost(_ raw: IslandEvent) async -> Bool {
        guard let event = Self.localTarget(raw), let bundle = JumpHost.bundle(for: event),
              let front = await Self.frontmost(), front.bundle == bundle else { return false }
        let config = JumpPreferences.load(root: root)
        let focused = await Task.detached(priority: .utility) {
            var check = event
            let remote = event.metadata["remote"]?.nonEmpty != nil
            if !event.metadata.firstValue("tmuxPane", "tmux_pane", "tmux_socket").isEmpty {
                guard !remote && config.multiplexers, let target = TerminalNavigation.resolveTmux(event, activate: false), target.active else { return false }
                check.metadata["tty"] = target.clientTTY
            }
            if !event.metadata.firstValue("zellij_pane_id", "herdr_pane_id").isEmpty { return false }
            if !remote && TerminalNavigation.hasNativeFocusCheck(check, bundle: bundle) {
                if bundle == JumpHost.wezterm { return TerminalNavigation.wezterm(check, activate: false) }
                // A mismatched terminal or browser tab cannot be rescued by a matching window title.
                return config.automation && TerminalNavigation.appleEvent(check, bundle: bundle, activate: false)
            }
            if config.accessibility {
                return AccessibleNavigation.locate(check, pid: front.pid, bundle: bundle, activate: false) == .exact
            }
            return false
        }.value
        guard focused else { return false }
        return await Self.frontmost()?.pid == front.pid
    }

    /// User-initiated navigation. Unknown targets degrade to activation of the identified,
    /// already-running host. A session can never inject shell text, keystrokes or a new command.
    public func jump(_ raw: IslandEvent, preferCodexApp: Bool = false) async -> JumpResult {
        guard let event = Self.localTarget(raw) else { return .unavailable }
        let config = JumpPreferences.load(root: root)
        let rules = config.customRules ? JumpRule.load(root: root) : []
        var available = JumpHost.bundle(for: event)
        var candidate = event
        let remote = event.metadata["remote"]?.nonEmpty != nil || event.metadata["source"] == "ssh"
        if !remote, let pid = Int32(event.metadata["pid"] ?? ""), let observed = ProcessIdentity.get(pid),
           observed.verifiedStart(for: event) {
            if candidate.metadata["tty"] == nil { candidate.metadata.put("tty", observed.tty) }
            if (available == nil || event.metadata.firstValue("hostBundleID","bundle_id","terminal","host").isEmpty),
               let identified = Self.hostFromAncestors(of: observed) {
                available = identified
                candidate.metadata["hostBundleID"] = identified
            }
        }
        if available == nil, let rule = rules.first(where: { $0.file.deletingPathExtension().lastPathComponent == event.agent }) {
            available = rule.bundleIdentifier
        }
        let usesTmux = !event.metadata.firstValue("tmuxPane", "tmux_pane", "tmux_socket").isEmpty
        var watchedMux: TmuxTarget?
        if !remote, config.multiplexers && usesTmux {
            watchedMux = await Task.detached(priority: .userInitiated) { TerminalNavigation.resolveTmux(event, activate: false) }.value
            if let mux = watchedMux, let proc = ProcessIdentity.get(mux.clientPID), let owner = Self.hostFromAncestors(of: proc) {
                available = owner
                candidate.metadata["hostBundleID"] = owner
            }
        }
        var host: JumpDestination?
        if let available { host = await Self.running(bundle: available) }
        if host == nil, !remote && event.agent == "codex" && preferCodexApp {
            host = await Self.running(bundle: JumpHost.codex)
        }
        guard let host else { return .unavailable }
        let activated = await Self.activate(host)
        guard activated else { return .unavailable }
        let bundle = host.bundle
        if !remote, let rule = rules.first(where: { $0.bundleIdentifier == bundle }) {
            guard let link = rule.url(for: candidate) else { return .partial(host.name) }
            try? await Task.sleep(for: .milliseconds(90))
            return await Self.open(link, in: host) ? .dispatched(host.name, route: "custom") : .partial(host.name)
        }

        if JumpHost.isWarp(bundle) && !config.warpTabs {
            return JumpResult(success: true, exact: false,
                              message: IslandText.t("已切换到 Warp，标签页跳转已关闭。", "Warp is active. Tab switching is off."),
                              route: "warp-activate")
        }

        var muxActivated = false
        if !remote, config.multiplexers {
            if let expected = watchedMux {
                let switched = await Task.detached(priority: .userInitiated) { TerminalNavigation.resolveTmux(event, activate: true, expected: expected) }.value
                if let switched, switched.clientPID == expected.clientPID {
                    muxActivated = true
                    candidate.metadata["tty"] = switched.clientTTY
                    candidate.metadata["pid"] = String(switched.clientPID)
                }
            } else if !event.metadata.firstValue("zellij_pane_id").isEmpty {
                muxActivated = await Task.detached(priority: .userInitiated) { TerminalNavigation.zellij(event) }.value
            } else if !event.metadata.firstValue("herdr_pane_id").isEmpty {
                muxActivated = await Task.detached(priority: .userInitiated) { TerminalNavigation.herdr(event) }.value
            }
        }
        let needsMux = usesTmux || !event.metadata.firstValue("zellij_pane_id", "herdr_pane_id").isEmpty
        let target = candidate
        if !remote, let link = JumpHost.existingLink(for: target, bundle: bundle, warpTabs: config.warpTabs),
           await Self.open(link, in: host) {
            return needsMux && !muxActivated ? .partial(host.name) : .dispatched(host.name, route: "session-link")
        }
        let editorTarget = !remote && config.extensions && JumpHost.hasEditorTerminalTarget(target, bundle: bundle)
        let editorLink = editorTarget ? JumpHost.editorURL(for: target, bundle: bundle, home: home) : nil
        if let editorLink, await Self.open(editorLink, in: host) {
            return needsMux && !muxActivated ? .partial(host.name) : .dispatched(host.name, route: "editor")
        }
        let result = await Task.detached(priority: .userInitiated) { () -> String? in
            if !remote {
                if host.name.caseInsensitiveCompare("Rex") == .orderedSame && TerminalNavigation.rex(target) { return "rex" }
                switch bundle {
                case JumpHost.orca:
                    let handle = target.metadata.firstValue("orca_terminal_handle", "orcaTerminalHandle")
                    if !handle.isEmpty && TerminalNavigation.orca(handle) { return "orca-terminal" }
                case JumpHost.wezterm:
                    if TerminalNavigation.wezterm(target, activate: true) { return "wezterm" }
                case JumpHost.cmux:
                    if TerminalNavigation.cmux(target) { return "cmux" }
                case JumpHost.kitty:
                    if TerminalNavigation.kitty(target) { return "kitty" }
                default: break
                }
                if config.automation && TerminalNavigation.appleEvent(target, bundle: bundle, activate: true) { return "automation" }
            }
            if config.accessibility {
                switch AccessibleNavigation.locate(target, pid: host.pid, bundle: bundle, activate: true) {
                case .exact: return "accessibility"
                case .window: return "workspace"
                case .none: break
                }
            }
            return nil
        }.value
        if let result, result != "workspace", !needsMux || muxActivated { return .targeted(muxActivated ? "multiplexer-" + result : result) }
        if !remote, bundle == JumpHost.kitty && !target.metadata.firstValue("kitty_window_id", "kittyWindowID").isEmpty {
            return JumpResult(success: true, exact: false,
                              message: IslandText.t("未能选中 Kitty 分屏。请在跳转设置中检查本地套接字配置。",
                                                    "Kitty could not focus the pane. Check its local socket in navigation settings."),
                              route: "kitty-activate")
        }
        if editorTarget && editorLink == nil {
            return JumpResult(success: true, exact: false,
                              message: IslandText.t("已切换到 \(host.name)。请在集成设置中安装对应的终端扩展，以定位分屏。",
                                                    "\(host.name) is active. Install its terminal extension in Integrations to focus a pane."),
                              route: "editor-activate")
        }
        if host.name.caseInsensitiveCompare("Rex") == .orderedSame && target.metadata["rex_block"] != nil {
            return JumpResult(success:true, exact:false,
                              message:IslandText.t("已打开 Rex。请确认 CLI 已安装并在 Rex 设置中开启 Remote Control。",
                                                   "Rex is active. Check that its CLI is installed and Remote Control is enabled."),
                              route:"rex-activate")
        }
        return .partial(host.name, route: result ?? (muxActivated ? "multiplexer" : "activate"))
    }

    /// For SSH transport, only the local relay can supply these local fields.
    /// Remote process IDs, panes, user-provided scripts and URLs cannot become a local command target.
    static func localTarget(_ event: IslandEvent) -> IslandEvent? {
        let m = event.metadata
        guard m["source"] == "ssh" else { return event }
        guard let bundle = m["localHostBundleID"], JumpRule.validBundle(bundle) else { return nil }
        var local = IslandEvent(agent: event.agent, sessionID: event.sessionID, phase: event.phase, timestamp: event.timestamp,
                                metadata: ["hostBundleID": bundle, "source": "localRelay"])
        for (from, to) in [("localTTY","tty"), ("localPID","pid"), ("localTmuxPane","tmuxPane"),
                           ("localOrcaHandle","orca_terminal_handle"), ("localITermSessionID","itermSessionID"),
                           ("localCmuxWorkspace","cmux_workspace_id"), ("localCmuxSurface","cmux_surface_id"),
                           ("localWezPane","wezterm_pane"), ("localGhosttySurface","ghostty_surface_id"),
                           ("localMuxSocket","tmux_socket"),("localZellijSession","zellij_session_name"),
                           ("localZellijPane","zellij_pane_id")] {
            if let value = m[from] { local.metadata[to] = value }
        }
        return local
    }

    private static func hostFromAncestors(of proc: ProcessIdentity) -> String? {
        var node = proc
        var seen = Set<Int32>()
        while seen.count < 22, seen.insert(node.pid).inserted, let parent = ProcessIdentity.get(node.parent), parent.started <= node.started {
            let path = parent.executable
            if let range = path.range(of: ".app/Contents/") {
                let url = URL(fileURLWithPath: String(path[..<range.lowerBound]) + ".app")
                if let bundle = Bundle(url: url)?.bundleIdentifier { return bundle }
            }
            node = parent
        }
        return nil
    }

    @MainActor private static func running(bundle: String) -> JumpDestination? {
        guard JumpRule.validBundle(bundle) else { return nil }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).filter { !$0.isTerminated && $0.processIdentifier != getpid() }
        guard let app = apps.first(where: \.isActive) ?? (apps.count == 1 ? apps.first : nil),
              let url = app.bundleURL else { return nil }
        return JumpDestination(bundle: bundle, pid: app.processIdentifier, name: app.localizedName ?? bundle, applicationURL: url)
    }

    @MainActor private static func frontmost() -> JumpDestination? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let id = app.bundleIdentifier, let url = app.bundleURL else { return nil }
        return JumpDestination(bundle: id, pid: app.processIdentifier, name: app.localizedName ?? id, applicationURL: url)
    }

    @MainActor private static func activate(_ host: JumpDestination) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: host.pid), app.bundleIdentifier == host.bundle else { return false }
        if app.isHidden { _ = app.unhide() }
        return app.isActive || app.activate(options: [])
    }

    @MainActor private static func open(_ url: URL, in host: JumpDestination) async -> Bool {
        // Dispatch to the intended app only, and only if it registered this scheme.
        guard let scheme = url.scheme?.lowercased(),
              let info = Bundle(url: host.applicationURL), info.bundleIdentifier == host.bundle,
              let types = info.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [Object],
              types.contains(where: { ($0["CFBundleURLSchemes"] as? [String] ?? []).map { $0.lowercased() }.contains(scheme) })
        else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.promptsUserIfNeeded = false
        do {
            let opened = try await NSWorkspace.shared.open([url], withApplicationAt: host.applicationURL, configuration: configuration)
            return opened.bundleIdentifier == host.bundle
        } catch { return false }
    }
}
