import AppKit
import ApplicationServices
import Foundation
import Security
import IslandCore

/// A value-only representation suitable for tests. No AX press is part of discovery.
struct DesktopDialog: Equatable {
    let bundle: String
    let pid: Int32
    let windowTitle: String
    let identifiers: Set<String>
    let texts: [String]
    let buttons: [String]
}

struct DesktopDecision: Equatable {
    let dialog: DesktopDialog
    let event: IslandEvent
    let allow: String?
    let deny: String?
    let options: [String]

    private static let affirmative: Set<String> = [
        "allow once", "allow just this once", "approve once", "run once", "yes, just this once", "yes, proceed",
        "allow", "approve", "yes", "run", "允许一次", "仅允许一次", "仅本次允许", "批准一次", "运行一次", "允许", "批准", "是，继续"
    ]
    private static let negative: Set<String> = [
        "no", "no, cancel", "no, continue without running it", "deny", "decline", "reject", "cancel", "don't allow",
        "do not allow", "拒绝", "取消", "不允许", "不，取消", "否"
    ]
    private static let approvalHeadings: Set<String> = [
        "would you like to run the following command?", "would you like to run this command?", "run this command?",
        "allow this command?", "do you want to run this command?", "do you want to allow this command?",
        "allow codex to run this command?", "allow claude to run this command?", "approve command", "approve command?",
        "运行此命令？", "是否运行以下命令？", "是否要运行以下命令？", "是否允许执行此命令？", "是否允许执行以下命令？",
        "允许此命令？", "是否允许 Codex 运行此命令？".lowercased(), "是否允许 Claude 运行此命令？".lowercased()
    ]

    static func allowed(_ candidate: IslandEvent, bundle: String) -> Bool {
        guard candidate.metadata["source"] == "log", candidate.parentKey == nil,
              candidate.metadata["remote"]?.nonEmpty == nil, JumpHost.bundle(for: candidate) == bundle,
              candidate.requestID == nil, candidate.sessionID.utf8.count >= 8,
              candidate.sessionID.utf8.count <= 200, candidate.phase.active || candidate.isAttention else { return false }
        switch bundle {
        case JumpHost.codex: return candidate.agent == "codex"
        case JumpHost.claude: return ["claude", "claude-desktop"].contains(candidate.agent)
        case JumpHost.antigravity: return ["antigravity", "agy"].contains(candidate.agent)
        default: return false
        }
    }

    private static func binds(_ candidate: IslandEvent, marker: String) -> Bool {
        let id = candidate.sessionID
        if marker == id || marker == candidate.metadata["desktop_session_id"] { return true }
        if let components = URLComponents(string: marker), let scheme = components.scheme {
            if scheme == "codex" && components.host == "threads" { return components.path == "/" + id }
            if scheme == "claude" && ["claude.ai", "code", "cowork"].contains(components.host) {
                return ["/" + id, "/chat/" + id, "/code/" + id].contains(components.path)
            }
        }
        return ["session-", "session:", "thread-", "thread:", "conversation-", "chat-"].contains { marker == $0 + id }
    }

    static func match(_ dialog: DesktopDialog, candidates: [IslandEvent]) -> Self? {
        guard dialog.pid > 1, (2...10).contains(dialog.buttons.count), dialog.texts.count <= 16, !dialog.texts.isEmpty,
              Set(dialog.buttons.map { $0.trimmed.lowercased() }).count == dialog.buttons.count,
              dialog.buttons.allSatisfy({ !$0.trimmed.isEmpty && $0.utf8.count <= 512 && !$0.contains("\n") }),
              dialog.texts.allSatisfy({ $0.utf8.count <= 4096 && MonitorText.clean($0) == $0.trimmed }) else { return nil }
        let eligible = candidates.filter { allowed($0, bundle: dialog.bundle) }
        let direct = eligible.filter { item in dialog.identifiers.contains { binds(item, marker: $0) } }
        let matched: IslandEvent
        if direct.count == 1, let event = direct.first, dialog.identifiers.allSatisfy({ binds(event, marker: $0) }) {
            matched = event
        } else if direct.isEmpty && dialog.identifiers.isEmpty {
            // Only an explicit transcript-level request may use a unique, exact, non-generic
            // window title as secondary evidence. A working command needs an actual thread ID.
            let titled = eligible.filter { !$0.title.isEmpty && $0.title == dialog.windowTitle }
            guard titled.count == 1, let event = titled.first, event.phase.interactive,
                  NavigationHints(event: event, bundle: dialog.bundle).titles.contains(dialog.windowTitle) else { return nil }
            matched = event
        } else { return nil }
        var event = matched
        event.metadata.removeValue(forKey: "initial")
        event.metadata.removeValue(forKey: "allowSession")
        event.metadata.removeValue(forKey: "jumpOnly")
        event.metadata.removeValue(forKey: "readOnly")
        event.metadata["source"] = "desktop"
        event.metadata["interactive"] = "true"
        let buttons = dialog.buttons
        if matched.phase == .question {
            guard matched.questions.count == 1, var question = matched.questions.first, !question.multiSelect,
                  !question.question.isEmpty, dialog.texts.contains(question.question),
                  question.options.count == buttons.count, Set(question.options.map(\.label)) == Set(buttons),
                  !buttons.contains(where: { $0.lowercased().matches(#"(always allow|full access|don't ask again|grant access|永久允许|始终允许|完全访问|不再询问)"#) })
            else { return nil }
            question.allowText = false
            event.questions = [question]
            event.phase = .question
            return Self(dialog: dialog, event: event, allow: nil, deny: nil, options: buttons)
        }
        let tool = matched.tool.lowercased()
        let command = matched.command
        guard matched.phase != .plan, ["bash", "shell", "exec_command", "shell_command", "run_shell_command", "run_command"].contains(tool),
              !command.isEmpty, command.utf8.count <= 1500, command == MonitorText.clean(command),
              !command.contains("…"), !command.contains("••••"), !command.contains("[redacted]"),
              !command.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }),
              dialog.texts.filter({ approvalHeadings.contains($0.trimmed.lowercased()) }).count == 1,
              dialog.texts.allSatisfy({ line in
                  approvalHeadings.contains(line.trimmed.lowercased()) || line == command || line == "$ " + command ||
                      line == matched.metadata["reason"]
              }),
              dialog.texts.filter({ $0 == command || $0 == "$ " + command }).count == 1,
              buttons.count == 2 else { return nil }
        let allows = buttons.filter { affirmative.contains($0.trimmed.lowercased()) }
        let denies = buttons.filter { negative.contains($0.trimmed.lowercased()) }
        guard allows.count == 1, denies.count == 1 else { return nil }
        event.phase = .approval
        event.message = dialog.texts.filter { $0 != command && $0 != "$ " + command }.joined(separator: "\n")
        guard event.message.utf8.count <= 2048 else { return nil }
        return Self(dialog: dialog, event: event, allow: allows[0], deny: denies[0], options: [])
    }

    func button(for reply: IslandReply) -> String? {
        switch reply.action {
        case .allow: return reply.text.isEmpty && reply.answers.isEmpty ? allow : nil
        case .deny: return reply.text.isEmpty && reply.answers.isEmpty ? deny : nil
        case .answer:
            guard event.phase == .question, let item = event.questions.first,
                  reply.answers.count == 1, let response = reply.answers[item.id], response.count == 1,
                  options.contains(response[0]), reply.text.isEmpty || reply.text == response[0] else { return nil }
            return response[0]
        case .passthrough, .allowSession, .feedback: return nil
        }
    }
}

private struct DesktopCapture {
    let decision: DesktopDecision
    let window: AXUIElement
    let dialog: AXUIElement
    let buttons: [String: AXUIElement]

    func agrees(with other: Self) -> Bool {
        decision == other.decision && CFEqual(window, other.window) && CFEqual(dialog, other.dialog)
            && buttons == other.buttons
    }
}

private enum DesktopAccessibility {
    static let knownTeams = [
        JumpHost.codex: "2DC432GLL2", JumpHost.claude: "Q6L2SF6YDW", JumpHost.antigravity: "EQHXZ8M8AV"
    ]

    static func trustedApplication(pid: Int32, bundle: String) -> Bool {
        guard pid > 1, let team = knownTeams[bundle] else { return false }
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        var guest: SecCode?
        var requirement: SecRequirement?
        let text = "anchor apple generic and identifier \"\(bundle)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    static func element(_ source: AXUIElement, _ attributeName: String) -> AXUIElement? {
        guard let value = attribute(source, attributeName), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func string(_ element: AXUIElement, _ name: String) -> String {
        let value = attribute(element, name)
        if let url = value as? URL { return url.absoluteString }
        return (value as? String ?? "").trimmed
    }

    static func isOwner(_ element: AXUIElement, pid: Int32) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(element, &owner) == .success && owner == pid
    }

    static func isDialog(_ element: AXUIElement) -> Bool {
        let role = string(element, "AXRole")
        let subrole = string(element, "AXSubrole")
        return role == "AXSheet" || role == "AXDialog" || (["AXGroup", "AXWindow"].contains(role)
            && ["AXDialog", "AXAlertDialog", "AXApplicationDialog", "AXApplicationAlertDialog"].contains(subrole))
    }

    static func collectMarkers(_ element: AXUIElement, into ids: inout Set<String>) {
        for attribute in ["AXDocument", "AXURL", "AXIdentifier", "AXDOMIdentifier"] {
            let text = string(element, attribute)
            if !text.isEmpty && text.utf8.count <= 512 &&
                (text.hasPrefix("codex://threads/") || text.hasPrefix("claude://") || UUID(uuidString: text) != nil ||
                 ["session-", "session:", "thread-", "thread:", "conversation-", "chat-"].contains(where: text.hasPrefix)) {
                ids.insert(text)
            }
        }
    }

    static func capture(candidates: [IslandEvent]) -> DesktopCapture? {
        guard !candidates.isEmpty, AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier,
              candidates.contains(where: { DesktopDecision.allowed($0, bundle: bundle) }),
              trustedApplication(pid: app.processIdentifier, bundle: bundle) else { return nil }
        let pid = app.processIdentifier
        let host = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(host, 0.08)
        guard let window = element(host, kAXFocusedWindowAttribute), !CFEqual(window, host), isOwner(window, pid: pid),
              let focus = element(host, kAXFocusedUIElementAttribute), isOwner(focus, pid: pid) else { return nil }
        // The focused control must be inside a real dialog. Never search chat messages for
        // approval text and never turn a plain web page or terminal output into an action.
        let deadline = DispatchTime.now() + 0.4
        var seen = Set<AXUIElement>()
        var idHints = Set<String>()
        var dialogs = [AXUIElement]()
        var cursor: AXUIElement? = focus
        while let current = cursor, seen.count < 32, seen.insert(current).inserted, DispatchTime.now() < deadline {
            if isDialog(current) { dialogs.append(current) }
            if !dialogs.isEmpty { collectMarkers(current, into: &idHints) }
            if CFEqual(window, current) { break }
            cursor = element(current, kAXParentAttribute)
        }
        guard dialogs.count == 1, let dialog = dialogs.first, seen.contains(window), isOwner(dialog, pid: pid) else { return nil }
        if let sheets = attribute(window, "AXSheets") as? [AXUIElement], sheets.count > 1 { return nil }
        if attribute(dialog, "AXHidden") as? Bool == true { return nil }
        var nodes = [dialog]
        var texts: [String] = []
        let heading = string(dialog, "AXTitle")
        if !heading.isEmpty { texts.append(heading) }
        var buttons: [String: AXUIElement] = [:]
        var labels = [String]()
        var index = 0
        seen.removeAll()
        while index < nodes.count {
            guard nodes.count <= 180, DispatchTime.now() < deadline else { return nil }
            let node = nodes[index]
            index += 1
            guard seen.insert(node).inserted, isOwner(node, pid: pid) else { return nil }
            let role = string(node, "AXRole")
            if attribute(node, "AXHidden") as? Bool == true { continue }
            switch role {
            case "AXTextField", "AXSecureTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
                 "AXMenuButton", "AXComboBox", "AXLink", "AXWebArea":
                return nil
            case "AXButton":
                let title = string(node, "AXTitle").nonEmpty ?? string(node, "AXDescription")
                var actions: CFArray?
                guard !title.isEmpty, buttons[title] == nil, attribute(node, "AXEnabled") as? Bool == true,
                      AXUIElementCopyActionNames(node, &actions) == .success,
                      (actions as? [String] ?? []).contains(kAXPressAction) else { return nil }
                buttons[title] = node
                labels.append(title)
                continue
            case "AXStaticText", "AXHeading":
                let text = string(node, "AXValue").nonEmpty ?? string(node, "AXTitle")
                if !text.isEmpty && !texts.contains(text) { texts.append(text) }
                continue
            default:
                if !CFEqual(node, dialog) && isDialog(node) { return nil }
            }
            if let children = attribute(node, "AXChildren") as? [AXUIElement] {
                guard children.count <= 120 else { return nil }
                nodes.append(contentsOf: children)
            }
        }
        let snapshot = DesktopDialog(bundle: bundle, pid: pid, windowTitle: string(window, "AXTitle"),
                                     identifiers: idHints, texts: texts, buttons: labels)
        guard let decision = DesktopDecision.match(snapshot, candidates: candidates),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return DesktopCapture(decision: decision, window: window, dialog: dialog, buttons: buttons)
    }

    static func apply(_ reply: IslandReply, to prior: DesktopCapture, candidates: [IslandEvent]) -> Bool {
        guard let label = prior.decision.button(for: reply),
              let current = capture(candidates: candidates), prior.agrees(with: current),
              let button = current.buttons[label], isOwner(button, pid: prior.decision.dialog.pid),
              attribute(button, "AXEnabled") as? Bool == true, string(button, "AXRole") == kAXButtonRole,
              (string(button, "AXTitle").nonEmpty ?? string(button, "AXDescription")) == label,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == prior.decision.dialog.pid else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }
}

/// Opt-in bridge for an already visible, verified local desktop request. It is inert until
/// start() and does not request macOS permission. Only a matching manual reply can press a button.
public final class DesktopRequestMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.island.desktop-requests", qos: .utility)
    private let sink: IslandSink
    private let fallback: @Sendable (IslandEvent) -> Void
    private var timer: DispatchSourceTimer?
    private var events = [String: IslandEvent]()
    private var shown: (id: String, capture: DesktopCapture)?
    private var dismissed: DesktopDialog?
    private var started = false
    private let specific = DispatchSpecificKey<Bool>()

    public init(sink: @escaping IslandSink, fallback: (@Sendable (IslandEvent) -> Void)? = nil) {
        self.sink = sink
        self.fallback = fallback ?? { event in
            Task { _ = await SessionJumper().jump(event) }
        }
        queue.setSpecific(key: specific, value: true)
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: 1.25, leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.discover() }
            self.timer = timer
            timer.resume()
        }
    }

    public func stop() {
        if DispatchQueue.getSpecific(key: specific) == true { shutdown() }
        else { queue.sync { shutdown() } }
    }

    static func signedHost(_ pid: Int32, bundle: String) -> Bool {
        DesktopAccessibility.trustedApplication(pid:pid,bundle:bundle)
    }

    /// Supply the local events from SessionMonitor. The desktop bridge never trusts
    /// a remote session, third-party hook or an event from a custom script as its identity.
    public func observe(_ event: IslandEvent) {
        guard event.metadata["source"] == "log", !Self.observesDesktopChat(event) else { return }
        queue.async { [weak self] in
            guard let self, self.started else { return }
            if let bundle = JumpHost.bundle(for: event), DesktopDecision.allowed(event, bundle: bundle) {
                self.events[event.key] = event
            } else {
                self.events[event.key] = nil
                if self.shown?.capture.decision.event.key == event.key { self.retire(using: event) }
            }
        }
    }

    private func shutdown() {
        started = false
        timer?.cancel()
        timer = nil
        events.removeAll()
        dismissed = nil
        retire()
    }

    private func discover() {
        guard started else { return }
        events = events.filter { Date().timeIntervalSince($0.value.timestamp) < 60 * 60 * 2 }
        guard let capture = DesktopAccessibility.capture(candidates: Array(events.values)) else {
            dismissed = nil
            retire()
            return
        }
        guard dismissed != capture.decision.dialog else { return }
        if let shown, shown.capture.agrees(with: capture) { return }
        retire()
        let id = "desktop-" + UUID().uuidString
        shown = (id, capture)
        var event = capture.decision.event
        event.timestamp = Date()
        event.metadata["requestID"] = id
        sink(event) { [weak self] reply in self?.submit(reply, id: id) }
    }

    private func submit(_ reply: IslandReply, id: String) {
        queue.async { [weak self] in
            guard let self, self.started, let current = self.shown, current.id == id else { return }
            self.shown = nil
            self.dismissed = current.capture.decision.dialog
            guard reply.action != .passthrough else { return }
            guard DesktopAccessibility.apply(reply, to: current.capture, candidates: Array(self.events.values)) else {
                self.fallback(current.capture.decision.event)
                return
            }
        }
    }

    private func retire(using event: IslandEvent? = nil) {
        guard let outstanding = shown else { return }
        shown = nil
        var resolved = event ?? outstanding.capture.decision.event
        resolved.timestamp = Date()
        resolved.metadata["source"] = "desktop"
        resolved.metadata["initial"] = "true"
        resolved.metadata["resolvedRequestID"] = outstanding.id
        resolved.metadata.removeValue(forKey: "requestID")
        resolved.metadata.removeValue(forKey: "interactive")
        if event == nil {
            resolved.phase = .waiting
            resolved.metadata["jumpOnly"] = "true"
        }
        sink(resolved, nil)
    }
}
