import Foundation
import AppKit
import ApplicationServices
import IslandCore

struct NavigationHints {
    let ids: Set<String>
    let titles: Set<String>
    let marker: String
    let project: String
    let isOrca: Bool

    init(event: IslandEvent, bundle: String) {
        let hints = [event.sessionID, event.metadata.firstValue("orca_session_id"), event.metadata.firstValue("orca_tab_id"),
                     event.metadata.firstValue("warp_terminal_session_id", "warp_session_id"),
                     event.metadata.firstValue("ghostty_surface_id", "ghosttySurfaceID"), event.metadata.firstValue("cursorAgentID")]
        let desktop = [event.metadata.firstValue("desktop_session_id"),event.metadata.firstValue("desktopSubID"),
                       event.metadata.firstValue("desktopBridgeID"),event.metadata.firstValue("conversationID")]
        ids = Set((hints + desktop).filter { $0.utf8.count >= 8 && $0.utf8.count <= 180 })
        marker = JumpHost.marker(for: event.sessionID) ?? ""
        let generic = Set(["codex", "claude", "new chat", "new session", "chat", "terminal", "codex chat", "claude chat",
                           "agent", "新会话", "新对话", "终端", "新聊天", "shell"])
        let values = [event.metadata.firstValue("orca_title"), event.metadata.firstValue("tabTitle", "windowTitle"), event.title]
        titles = Set(values.map(\.trimmed).filter { $0.count >= 2 && $0.count <= 250 && !generic.contains($0.lowercased()) })
        isOrca = bundle == JumpHost.orca
        project = event.projectName
    }

    func score(identifier: String, labels: [String]) -> Int {
        if !identifier.isEmpty && ids.contains(identifier) { return 110 }
        for id in ids where identifier.hasSuffix(":" + id) || identifier.hasSuffix("-" + id)
            || identifier.hasSuffix("/" + id) || identifier.hasSuffix("=" + id) { return 100 }
        for label in labels where !label.isEmpty && label.count <= 320 {
            if !marker.isEmpty && label.contains(marker) { return 98 }
            if titles.contains(label.trimmed) { return 90 }
            let stripped = label.trimmingCharacters(in: CharacterSet(charactersIn: "●○◉◌◍ \u{200B}\t\n"))
            if titles.contains(stripped) { return 84 }
            if isOrca, titles.contains(where: { name in
                label.hasSuffix(" · " + name) || label.hasSuffix(", " + name) || label.hasSuffix("，" + name) ||
                label.hasPrefix(name + " · ") || label.hasPrefix(name + ", ") || label.hasPrefix(name + "，")
            }) { return 78 }
        }
        return 0
    }

    func workspaceMatches(_ title: String) -> Bool {
        guard !project.isEmpty, project.count > 1 else { return false }
        let fields = title.components(separatedBy: CharacterSet(charactersIn: "–—·|"))
            .flatMap { $0.components(separatedBy: " - ") }.map(\.trimmed)
        return fields.contains(project)
    }
}

enum AccessibleNavigation {
    enum Match { case exact, window, none }

    private struct Candidate {
        let element: AXUIElement
        let window: AXUIElement
        let rank: Int
        let selected: Bool
    }

    private struct Node {
        let value: AXUIElement
        let window: AXUIElement
        let parent: AXUIElement?
        let depth: Int
        let inNavigation: Bool
        let parentRole: String
        let selected: Bool
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(parent, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func windows(_ app: AXUIElement, activate: Bool) -> [AXUIElement] {
        if !activate {
            // A selected tab in a background window must not suppress an alert.
            guard let focused = element(app, kAXFocusedWindowAttribute), !CFEqual(focused, app) else { return [] }
            return [focused]
        }
        return (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).filter { !CFEqual($0, app) }
    }

    static func locate(_ event: IslandEvent, pid: Int32, bundle: String, activate: Bool) -> Match {
        guard pid > 1, AXIsProcessTrusted(), pid != getpid() else { return .none }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, activate ? 0.22 : 0.08)
        let hints = NavigationHints(event: event, bundle: bundle)
        var candidates: [Candidate] = []
        var windows = windows(app, activate: activate)
        // Electron defers its accessibility tree until a client requests it. Ask only
        // on an explicit jump, never while monitoring. Restore the original state.
        var manual = false
        if activate, windows.isEmpty, attribute(app, "AXManualAccessibility") as? Bool == false {
            manual = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
            if manual {
                for _ in 0..<6 {
                    usleep(35_000)
                    windows = Self.windows(app, activate: true)
                    if !windows.isEmpty { break }
                }
            }
        }
        defer {
            if manual { AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanFalse) }
        }
        guard !windows.isEmpty else { return .none }
        let budget = DispatchTime.now() + (activate ? 1.05 : 0.18)
        var queue: [Node] = []
        var workspaces: [AXUIElement] = []
        for window in windows.prefix(20) {
            let title = attribute(window, kAXTitleAttribute) as? String ?? ""
            let exact = hints.score(identifier: "", labels: [title])
            if exact >= 90 {
                candidates.append(Candidate(element: window, window: window, rank: exact - 8, selected: true))
            } else if (JumpHost.editors.keys.contains(bundle) || bundle == JumpHost.zed) && hints.workspaceMatches(title) {
                workspaces.append(window)
            }
            queue.append(Node(value: window, window: window, parent: nil, depth: 0, inNavigation: false, parentRole: "", selected: false))
        }
        let keys = ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXIdentifier", "AXDOMIdentifier", "AXSelected", "AXFocused"] as CFArray
        let leaves: Set<String> = ["AXTextArea", "AXTextField", "AXSecureTextField", "AXImage", "AXMenu", "AXMenuBar", "AXToolbar", "AXScrollBar", "AXApplication", "AXLink"]
        let groups: Set<String> = ["AXTabGroup", "AXOutline", "AXList", "AXRadioGroup"]
        let tabs: Set<String> = ["AXTab", "AXRadioButton", "AXTreeItem", "AXRow"]
        var cursor = 0
        var visited = Set<AXUIElement>()
        while cursor < queue.count, cursor < 1_600, DispatchTime.now() < budget {
            let node = queue[cursor]
            cursor += 1
            guard visited.insert(node.value).inserted else { continue }
            var array: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node.value, keys, [], &array) == .success,
                  let values = array as? [AnyObject], values.count == CFArrayGetCount(keys),
                  let role = values[0] as? String, !leaves.contains(role) else { continue }
            let subrole = values[1] as? String ?? ""
            let identifier = (values[4] as? String)?.nonEmpty ?? (values[5] as? String ?? "")
            let tab = tabs.contains(role) || subrole == "AXTabButton" || subrole == "AXOutlineRow"
            let inNav = node.inNavigation || groups.contains(role)
            let button = role == "AXButton" && (inNav || hints.ids.contains(identifier))
            let label = role == "AXStaticText" && tabs.contains(node.parentRole)
            var selected = node.selected || (values[6] as? Bool == true) || (values[7] as? Bool == true)
            if (tab || button || label) && role != "AXWindow" {
                var labels = [values[2] as? String ?? "", values[3] as? String ?? ""]
                if role == "AXStaticText" {
                    if let title = attribute(node.value, kAXValueAttribute) as? String { labels.append(title) }
                } else if tab, !selected {
                    selected = (attribute(node.value, kAXValueAttribute) as? NSNumber)?.boolValue == true
                }
                let score = hints.score(identifier: identifier, labels: labels)
                if score > 0 {
                    let control = label ? node.parent ?? node.value : node.value
                    let priority = score + ((role == "AXRadioButton" || subrole == "AXTabButton") ? 4 : 0)
                    let hit = Candidate(element: control, window: node.window, rank: priority, selected: selected)
                    if !candidates.contains(where: { CFEqual($0.element, control) }) { candidates.append(hit) }
                }
            }
            if role == "AXStaticText" || node.depth >= 24 || queue.count >= 2_800 { continue }
            var children: CFArray?
            if AXUIElementCopyAttributeValues(node.value, kAXChildrenAttribute as CFString, 0, 220, &children) == .success,
               let elements = children as? [AXUIElement] {
                for child in elements {
                    queue.append(Node(value: child, window: node.window, parent: node.value,
                                      depth: node.depth + 1, inNavigation: inNav, parentRole: role, selected: selected && (tab || button)))
                }
            }
        }
        if let highest = candidates.map(\.rank).max() {
            let best = candidates.filter { $0.rank == highest }
            // No positional guesses when two tabs have the same title.
            guard best.count == 1, let target = best.first else { return .none }
            // A partial title-only scan is not proof of uniqueness.
            if cursor < queue.count && target.rank < 98 { return .none }
            if !activate { return target.selected ? .exact : .none }
            if CFEqual(target.element, target.window) {
                return AXUIElementPerformAction(target.window, kAXRaiseAction as CFString) == .success ? .exact : .none
            }
            guard target.selected || AXUIElementPerformAction(target.element, kAXPressAction as CFString) == .success else { return .none }
            AXUIElementPerformAction(target.window, kAXRaiseAction as CFString)
            return .exact
        }
        if activate, workspaces.count == 1, let workspace = workspaces.first {
            return AXUIElementPerformAction(workspace, kAXRaiseAction as CFString) == .success ? .window : .none
        }
        return .none
    }
}
