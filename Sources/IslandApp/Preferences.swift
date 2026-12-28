import Carbon.HIToolbox
import IslandCore
import SwiftUI

@inline(__always) func tr(_ zh: String, _ en: String) -> String { IslandText.t(zh, en) }

struct KeyChord: Codable, Equatable, Hashable {
    var key: UInt32
    var modifiers: UInt32
    init(_ code: Int, _ flags: NSEvent.ModifierFlags) {
        key = UInt32(code)
        modifiers = UInt32(flags.intersection([.control, .option, .shift, .command]).rawValue)
    }
    var flags: NSEvent.ModifierFlags { .init(rawValue: UInt(modifiers)) }
    var carbonFlags: UInt32 {
        var raw: UInt32 = 0
        if flags.contains(.command) { raw |= UInt32(cmdKey) }
        if flags.contains(.option) { raw |= UInt32(optionKey) }
        if flags.contains(.shift) { raw |= UInt32(shiftKey) }
        if flags.contains(.control) { raw |= UInt32(controlKey) }
        return raw
    }
    var name: String {
        let names = [
            "A", "S", "D", "F", "H", "G", "Z", "X", "C", "V", "§", "B", "Q", "W", "E", "R", "Y", "T", "1", "2", "3",
            "4", "6", "5", "=", "9", "7", "-", "8", "0", "]", "O", "U", "[", "I", "P", "↩", "L", "J", "'", "K", ";",
            #"\"#, ",", "/", "N", "M", ".", "⇥", "Space", "\u{60}", "⌫", "", "⎋",
        ]
        let label =
            Int(key) < names.count
            ? names[Int(key)]
            : ([
                123: "←", 124: "→", 125: "↓", 126: "↑", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
                98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
            ][Int(key)] ?? "∙\(key)")
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + label
    }
    static let switcher = KeyChord(kVK_ANSI_G, [.control])
    static let usage = KeyChord(kVK_ANSI_U, [.control, .option])
}

enum HostedPolicy: String, Codable, CaseIterable {
    case off, approvals, native, hidden
    var name: String {
        switch self {
        case .off: return tr("交给 Island", "Use Island")
        case .approvals: return tr("审批交给 App", "Approvals in app")
        case .native: return tr("审批和提问交给 App", "Both in app")
        case .hidden: return tr("不显示", "Hide")
        }
    }
}

struct IslandSettings: Codable, Equatable {
    var language = "auto"
    var showIsland = true
    var enabled = true
    var screen = "main"
    var autoHide = false
    var hideFullScreen = true
    var expandHover = true
    var hoverDelay = 0.15
    var autoCollapse = true
    var expandAttention = true
    var smartSuppression = true
    var disableJump = false
    var cleanupHours = 2.0
    var compact = false
    var width = 648.0
    var height = 540.0
    var completionHeight = 260.0
    var fontSize = 11.0
    var customNotchWidth = 0.0
    var customNotchHeight = 0.0
    var glass = false
    var transparency = 0.68
    var readability = 0.67
    var projectName = true
    var showBranch = true
    var showDetail = true
    var showAgentIcon = false
    var showHostIcon = false
    var showModel = false
    var showEffort = false
    var showOutputSpeed = false
    var showTasks = true
    var showChildren = true
    var showBackground = false
    var soundMuted = false
    var shortcuts = true
    var switchShortcutActive = true
    var usageShortcutActive = true
    var panelBindings = [String: Int]()
    var switchKey = KeyChord.switcher
    var usageKey = KeyChord.usage
    var reverseSwitcher = true
    var panelModifier = "control"
    var filters: [SessionFilter] = []
    var silence = Set(SilencePreset.allCases)
    var hostedApps: [String: HostedPolicy] = [:]
    var nativeClaude = false
    var codexPolicy = "focus"
    var cursorPolicy = "auto"
    var codexAppJump = false
    var kiroHint = 20
    var usageTab = false
    var desktopInteraction = false
    var claudeDesktop = true
    var directTaps = false
    var aiNaming = false
    var autoRestart = false
    var launchGuide = true
    var dynamicFusion = true
    var monitorLogs = true
    var openAtLogin = false
    var mutedUntil: Date?
    var recordingKey: String?
    var panelFlags: NSEvent.ModifierFlags {
        switch panelModifier {
        case "control": return .control
        case "option": return .option
        default: return .command
        }
    }
    var modifierName: String { panelModifier == "control" ? "⌃" : panelModifier == "option" ? "⌥" : "⌘" }
    func normalized() -> IslandSettings {
        var s = self
        s.fontSize = min(18, max(9, fontSize))
        s.width = min(1050, max(390, width))
        s.height = min(1200, max(200, height))
        s.completionHeight = min(720, max(80, completionHeight))
        s.customNotchWidth = min(380, max(0, customNotchWidth))
        s.customNotchHeight = min(68, max(0, customNotchHeight))
        s.hoverDelay = min(3, max(0, hoverDelay))
        s.panelBindings = panelBindings.filter { PanelAction(rawValue: $0.key) != nil && (0...126).contains($0.value) }
        s.recordingKey = nil
        return s
    }
    static func load(from defaults: UserDefaults) -> IslandSettings {
        guard let data = defaults.data(forKey: "IslandPreferences"),
            let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let base = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(IslandSettings()))
                as? [String: Any],
            let merged = try? JSONSerialization.data(withJSONObject: base.merging(saved) { _, value in value }),
            let config = try? JSONDecoder().decode(Self.self, from: merged)
        else { return IslandSettings() }
        return config.normalized()
    }
    func save(in defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: "IslandPreferences") }
        if defaults.string(forKey: "IslandLanguage") != language { defaults.set(language, forKey: "IslandLanguage") }
    }
}

enum PanelMode: Equatable {
    case collapsed, sessions, switcher, attention, completion, usage, notice, background
    var expanded: Bool { self != .collapsed }
    var permitsNavigation: Bool { self == .sessions || self == .attention || self == .switcher }
    var permitsSessionKeys: Bool { permitsNavigation || self == .completion }
    var automated: Bool { self == .completion || self == .attention || self == .notice }
}
struct WebRequestInfo: Equatable {
    let service: String
    let host: String
    let opened: Bool
}

struct CompactSignal: Equatable {
    var sequence: UInt64 = 0
    var phase: IslandPhase = .idle
}

struct IslandNotice: Equatable {
    var title: String
    var message: String
    var icon: String = "info.circle.fill"
    var positive: Bool = false
    var glance: UsageGlance?
    var destination: SettingsPage?
}

enum SettingsPage: String, Identifiable, CaseIterable {
    case general, integrations, notifications, display, sound, usage, shortcuts, ssh, extensions, labs, companion,
        status, about, filters
    var id: Self { self }
    var title: String {
        switch self {
        case .general: return tr("通用", "General")
        case .display: return tr("显示", "Display")

        case .integrations: return tr("集成", "Integrations")
        case .usage: return tr("用量", "Usage")
        case .notifications: return tr("通知", "Notifications")
        case .sound: return tr("声音", "Sounds")
        case .shortcuts: return tr("快捷键", "Shortcuts")
        case .filters: return tr("会话过滤", "Filters")
        case .extensions: return tr("扩展", "Extensions")
        case .ssh: return tr("SSH 远程", "SSH Remote")
        case .companion: return "iPhone"
        case .labs: return tr("实验室", "Labs")
        case .status: return tr("本机状态", "Local status")
        case .about: return tr("关于", "About")
        }
    }
    var icon: String {
        switch self {
        case .general: return "gearshape.fill"
        case .display: return "textformat.size"

        case .integrations: return "puzzlepiece.extension.fill"
        case .usage: return "gauge.with.dots.needle.67percent"
        case .notifications: return "bell.badge.fill"
        case .sound: return "speaker.wave.2.fill"
        case .shortcuts: return "keyboard.fill"
        case .filters: return "line.3.horizontal.decrease"
        case .extensions: return "square.grid.2x2.fill"
        case .ssh: return "network"
        case .companion: return "iphone"
        case .labs: return "flask.fill"
        case .status: return "wallet.pass.fill"
        case .about: return "info.circle.fill"
        }
    }
}

enum PanelAction: String, CaseIterable {
    case approve, deny, similar, jump, submit
    var defaultCode: Int {
        switch self {
        case .approve: return kVK_ANSI_Y
        case .deny: return kVK_ANSI_N
        case .similar: return kVK_ANSI_A
        case .jump: return kVK_RightArrow
        case .submit: return kVK_Return
        }
    }
    var name: String {
        switch self {
        case .approve: return tr("批准", "Approve")
        case .deny: return tr("拒绝", "Deny")
        case .similar: return tr("本会话允许同类请求", "Allow similar requests")
        case .jump: return tr("跳转到终端", "Jump to terminal")
        case .submit: return tr("提交多选", "Submit selection")
        }
    }
}
extension IslandSettings {
    func code(_ action: PanelAction) -> Int { panelBindings[action.rawValue] ?? action.defaultCode }
    func hint(_ action: PanelAction) -> String { KeyChord(code(action), panelFlags).name }
    mutating func record(_ chord: KeyChord, for field: String) -> Bool {
        if let action = PanelAction(rawValue: field) {
            let key = Int(chord.key)
            let blocked = [
                kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8,
                kVK_ANSI_9,
                kVK_Escape, kVK_UpArrow, kVK_DownArrow, kVK_Tab, kVK_Delete, kVK_ForwardDelete,
            ]
            let candidate = KeyChord(key, panelFlags)
            guard !blocked.contains(key), candidate != switchKey, candidate != usageKey,
                !PanelAction.allCases.contains(where: { $0 != action && code($0) == key })
            else { return false }
            panelBindings[field] = key
            return true
        }
        guard chord.flags.contains(.command) || chord.flags.contains(.option) || chord.flags.contains(.control),
            !PanelAction.allCases.contains(where: { KeyChord(code($0), panelFlags) == chord })
        else { return false }
        switch field {
        case "usage" where chord != switchKey:
            usageKey = chord
            usageShortcutActive = true
            return true
        case "switch" where chord != usageKey:
            switchKey = chord
            switchShortcutActive = true
            return true
        default: return false
        }
    }
}
