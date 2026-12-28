import Foundation

public enum UsageSourceType: String, CaseIterable, Codable, Sendable {
    case script, relay, deepseek, devin
    case miniMax, miniMaxCN, glm, zai, cursorTeam, xai, antigravityCLI, kimiWeb
    public var title: String {
        switch self {
        case .script: return uText("脚本推送", "Script push")
        case .relay: return uText("New API 中转站", "New API relay")
        case .deepseek: return uText("DeepSeek 余额", "DeepSeek balance")
        case .devin: return "Devin Enterprise"
        case .miniMax: return uText("MiniMax 国际 · M Plan", "MiniMax Global · M Plan")
        case .miniMaxCN: return uText("MiniMax 国内 · M Plan", "MiniMax China · M Plan")
        case .glm: return uText("智谱 GLM Coding Plan", "GLM Coding Plan · China")
        case .zai: return "Z.ai Coding Plan"
        case .cursorTeam: return uText("Cursor / Grok Build 团队", "Cursor / Grok Build Team")
        case .xai: return uText("Grok · xAI API 余额", "Grok · xAI API credits")
        case .antigravityCLI: return "Antigravity CLI"
        case .kimiWeb: return uText("Kimi Code 本机服务", "Kimi Code local server")
        }
    }
    var symbol: String {
        switch self {
        case .script: return "terminal"
        case .relay, .kimiWeb: return "server.rack"
        case .deepseek: return "wallet.bifold"
        case .devin, .cursorTeam: return "building.2"
        case .miniMax, .miniMaxCN: return "waveform"
        case .glm, .zai: return "cpu"
        case .antigravityCLI: return "terminal"
        case .xai: return "creditcard"
        }
    }
}

public struct UsageSource: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var kind: UsageSourceType
    public var name: String
    public var enabled: Bool
    public var symbol: String
    public var server: String
    public var userID: String
    public var refreshMinutes: Int?
    public var display: Display
    public var walletThresholds: [String: Decimal]

    public enum Display: String, CaseIterable, Codable, Sendable {
        case auto, value, total, windows
        var title: String {
            switch self {
            case .auto: return uText("自动混排", "Automatic")
            case .value: return uText("仅余额数值", "Balance only")
            case .total: return uText("余额和总额", "Balance and limit")
            case .windows: return uText("仅额度窗口", "Windows only")
            }
        }
    }

    public init(kind: UsageSourceType = .script, name: String, server: String = "", userID: String = "", refreshMinutes: Int? = nil) {
        id = "custom." + UUID().uuidString.lowercased()
        self.kind = kind
        self.name = name
        self.server = server
        self.userID = userID
        self.refreshMinutes = refreshMinutes
        symbol = kind.symbol
        enabled = true
        display = .auto
        walletThresholds = [:]
    }

    static func walletKey(index: Int, amount: UsageAmount) -> String {
        "\(index):\(amount.isCurrency ? "currency" : "unit"):\(amount.unit)"
    }
}

public struct UsagePreferences: Codable, Equatable, Sendable {
    // Quota
    public var enabled = true
    public var preferredProvider = "auto"
    public var remaining = true
    public var hideAccountEmails = false
    public var codexCreditDisplay: CodexCreditDisplay = .credits
    public var showCollapsed = false
    public var showMenuBar = false
    public var menuBarStyle: UsageMenuStyle = .pair
    public var menuBarProviders: [String] = []
    public var showResetCards = true
    public var disabledProviders: Set<String> = []
    public var sources: [UsageSource] = []
    public var bindings: [String: String] = [:]
    public var accountNames: [String: String] = [:]
    public var localCodexRefresh = false
    public var codexResetAutoUse = false
    var codexResetAuthorizedID = ""
    public var autoUseExpiryMinutes = 30
    public var autoUseWeeklyPercent = 95
    public var warnEnabled = true
    public var warningThresholds = [80, 90]
    public var mutedThresholds: Set<Int> = []
    public var warnShort = true
    public var warnLong = true
    public var resetReminder = true
    public var cardReceived = true
    public var cardExpiryEnabled = true
    public var cardExpiryHours = [168, 12]

    // Panel and notification behavior
    public var expandOnCompletion = true
    public var expandOnAttention = true
    public var dwellSeconds: Double = 5
    public var dismissOnOutsideClick = true
    public var notifyChildren = false
    public var reminderSeconds = 0
    public var remindCompleted = false
    public var remindPending = true
    public var quietDuringFocus = false
    public var quietDuringScreenSharing = true
    public var quietInFullscreen = false
    public var quietWhenLocked = true
    public var macBanners = false

    // iPhone secrets are saved separately in Keychain.
    public var barkEnabled = false
    public var barkConfigured = false
    public var barkAwayOnly = true
    public var barkDetailed = false
    public var barkEvents: Set<String> = ["approval", "question", "completed", "warning", "usage"]

    // Audio
    public var soundsEnabled = true
    public var volume: Double = 0.30
    public var soundTheme = "builtin"
    public var eventSounds: [String: String] = ["taskAcknowledge": "off", "idleReminder": "off", "userSpam": "off"]
    public var quietHours = false
    public var quietStartMinutes = 22 * 60
    public var quietEndMinutes = 8 * 60

    public init() {}

    public func soundMuted(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard soundsEnabled, volume > 0 else { return true }
        guard quietHours else { return false }
        let current = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        if quietStartMinutes == quietEndMinutes { return true }
        if quietStartMinutes > quietEndMinutes { return current >= quietStartMinutes || current < quietEndMinutes }
        return current >= quietStartMinutes && current < quietEndMinutes
    }

    public func tracks(_ provider: String) -> Bool {
        guard enabled, !disabledProviders.contains(provider) else { return false }
        if provider.hasPrefix("custom.") { return sources.contains { $0.id == provider && $0.enabled } }
        return true
    }

    static let storageKey = "IslandUsage.preferences.v1"

    static func load(from defaults: UserDefaults) -> UsagePreferences {
        guard let bytes = defaults.data(forKey: storageKey),
              let fields = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let baseline = try? JSONEncoder().encode(Self()),
              var base = try? JSONSerialization.jsonObject(with: baseline) as? [String: Any] else { return Self() }
        // Merge with defaults so adding a preference keeps older settings intact.
        for (key, value) in fields where base[key] != nil { base[key] = value }
        guard let merged = try? JSONSerialization.data(withJSONObject: base),
              var value = try? JSONDecoder().decode(Self.self, from: merged) else { return Self() }
        // Zero is the explicit “Until dismissed” option.
        if value.dwellSeconds != 0 { value.dwellSeconds = min(300, max(1, value.dwellSeconds)) }
        value.volume = min(1, max(0, value.volume))
        value.warningThresholds = Array(Set(value.warningThresholds.filter { (1...99).contains($0) })).sorted()
        value.cardExpiryHours = Array(Set(value.cardExpiryHours.filter { (1...8760).contains($0) })).sorted(by: >)
        value.sources = value.sources.filter { $0.id.hasPrefix("custom.") && UUID(uuidString: String($0.id.dropFirst(7))) != nil }
        return value
    }

    func persist(in defaults: UserDefaults) {
        if let bytes = try? JSONEncoder().encode(self) { defaults.set(bytes, forKey: Self.storageKey) }
    }
}
