import Foundation
import AppKit
import CryptoKit
import UserNotifications
import Intents
import IslandCore

struct BarkConfiguration: Codable, Equatable {
    var deviceKey = ""
    var selfHosted = false
    var server = ""
    var encrypted = false
    var key = ""
    var iv = ""

    mutating func prepareEncryption() {
        if key.isEmpty { key = Self.randomASCII(count: 32) }
        if iv.isEmpty { iv = Self.randomASCII(count: 12) }
    }

    static func randomASCII(count: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var rng = SystemRandomNumberGenerator()
        return String((0..<count).map { _ in alphabet[Int.random(in: alphabet.indices, using: &rng)] })
    }

    func connection() throws -> (url: URL, auth: String?) {
        guard deviceKey.range(of: #"^[A-Za-z0-9_-]{4,256}\z"#, options: .regularExpression) != nil else { throw BarkError.device }
        let base = try UsageTransport.base(selfHosted ? server : "https://api.day.app", acceptsLoopback: false, acceptsBasic: true)
        guard !encrypted || key.utf8.count == 32 && iv.utf8.count == 12 else { throw BarkError.encryption }
        return (base.url.appendingPathComponent("push"), base.auth)
    }
}

enum BarkError: Error {
    case device, encryption, certificate, endpoint, credentials, network, server
    var message: String {
        switch self {
        case .device: return uText("请检查 Bark 设备密钥。", "Check the Bark device key.")
        case .encryption: return uText("无法加密通知内容。", "Unable to encrypt the notification.")
        case .certificate: return uText("无法验证 HTTPS 证书。", "The HTTPS certificate could not be verified.")
        case .endpoint: return uText("请确认服务器支持 HTTPS 和 /push。", "Check the server's HTTPS /push endpoint.")
        case .credentials: return uText("服务器拒绝了凭据。", "The server rejected the credentials.")
        case .network: return uText("无法连接服务器。", "Unable to reach the server.")
        case .server: return uText("Bark 服务器返回错误。", "Bark returned an error.")
        }
    }
}

/// Goal outcomes come from the monitor's structured status. Interactive
/// requests always keep the action the user needs to take.
enum GoalWarning: String {
    case blocked, budget = "budget_limited", usage = "usage_limited"

    init?(_ event: IslandEvent) {
        guard event.phase == .failed || event.phase == .completed ||
              (event.phase == .waiting && event.questions.isEmpty && event.requestID == nil),
              let value = event.metadata["goalStatus"] else { return nil }
        self.init(rawValue: value)
    }

    var title: String {
        switch self {
        case .blocked: return uText("目标已受阻", "Goal blocked")
        case .budget: return uText("目标预算受限", "Goal budget limited")
        case .usage: return uText("目标用量受限", "Goal usage limited")
        }
    }

    var body: String {
        switch self {
        case .blocked: return uText("在 Mac 上查看目标进度和受阻原因。", "Review the blocked goal on your Mac.")
        case .budget: return uText("在 Mac 上检查此目标的预算。", "Review the goal budget on your Mac.")
        case .usage: return uText("在 Mac 上检查剩余用量。", "Check your remaining quota on your Mac.")
        }
    }

    var sound: SoundEvent { self == .blocked ? .taskError : .resourceLimit }
}

struct BarkMessage {
    var id: String
    var category: String
    var title: String
    var body: String
    var remove = false

    init(id: String, category: String, title: String, body: String, remove: Bool = false) {
        self.id = id
        self.category = category
        self.title = title
        self.body = body
        self.remove = remove
    }

    init?(event: IslandEvent, detailed: Bool, hideEmails: Bool = false) {
        let title: String
        let body: String
        let category: String
        if let warning = GoalWarning(event) {
            title = warning.title
            body = warning.body
            category = "warning"
        } else {
            switch event.phase {
            case .approval, .plan:
                title = uText("需要审批", "Approval needed")
                body = uText("请回到 Mac 批准或拒绝。", "Approve or reject on your Mac.")
                category = "approval"
            case .question, .waiting:
                title = uText("等待回答", "Question waiting")
                body = uText("请回到 Mac 回答。", "Answer on your Mac.")
                category = "question"
            case .completed:
                title = uText("任务完成", "Task complete")
                body = uText("在 Mac 上查看回复。", "Open your Mac to view the reply.")
                category = "completed"
            case .failed:
                title = uText("运行出错", "Task failed")
                body = uText("在 Mac 上查看错误原因。", "Check the error on your Mac.")
                category = "warning"
            default: return nil
            }
        }
        func clean(_ text: String, limit: Int) -> String {
            let input = hideEmails ? Self.hideAddresses(String(text.prefix(4096))) : text
            return Self.clean(input, limit: limit)
        }
        let project = clean(event.projectName, limit: 60)
        let agent = clean(event.agentName, limit: 48)
        let header = [agent, project, title].filter { !$0.isEmpty }.joined(separator: " · ")
        var message = body
        if detailed {
            let shortTitle = clean(event.title, limit: 80)
            let excerpt = clean(event.questions.first?.question ?? event.message, limit: 240)
            message = [shortTitle, excerpt.isEmpty ? body : excerpt].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        self.init(id: localID(event.key), category: category, title: header, body: message)
    }

    static func hideAddresses(_ value: String) -> String {
        guard value.contains("@") else { return value }
        return value.replacingOccurrences(of: #"[^\s<>@]+@[^\s<>@]+"#, with: "•••", options: .regularExpression)
    }

    // Free-form prompts, shell commands and raw tool results are never default notification text.
    static func clean(_ text: String, limit: Int) -> String {
        var value = String(text.prefix(4096))
        for pattern in [
            #"(?i)(?:https?://)\S+"#,
            #"(?i)(?:bearer|password|passwd|access[_-]?token|secret|api[_-]?key|authorization)\s*[:=]?\s*\S+"#,
            #"(?i)\b(?:sk-|gh[pousr]_|xox[bpars]-)[A-Za-z0-9_-]{6,}"#,
            #"(?:/Users|/home)/[^/\s]+"#,
            #"[A-Za-z0-9\-_.]{48,}"#
        ] { value = value.replacingOccurrences(of: pattern, with: "•••", options: .regularExpression) }
        value = value.components(separatedBy: .controlCharacters).joined(separator: " ")
        return String(value.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(limit))
    }

    static func test() -> Self {
        .init(id: "island-test", category: "test", title: "Island",
              body: uText("可以向这台设备发送 Bark 通知。", "Bark notifications are connected to this device."))
    }

    func request(config: BarkConfiguration) throws -> URLRequest {
        let endpoint: (url: URL, auth: String?)
        do { endpoint = try config.connection() }
        catch let error as BarkError { throw error }
        catch { throw BarkError.endpoint }
        var output: [String: String] = ["device_key": config.deviceKey, "id": id]
        let content = ["title": title, "body": body, "group": "Island"]
        if remove {
            output["delete"] = "1"
        } else if config.encrypted {
            // Bark accepts a per-request IV. Never reuse the setup IV with AES-GCM.
            let nonce = BarkConfiguration.randomASCII(count: 12)
            let bytes = try JSONSerialization.data(withJSONObject: content)
            let ciphertext = try AES.GCM.seal(bytes, using: .init(data: Data(config.key.utf8)), nonce: .init(data: Data(nonce.utf8)))
            output["ciphertext"] = (ciphertext.ciphertext + ciphertext.tag).base64EncodedString()
            output["iv"] = nonce
        } else {
            output.merge(content) { _, value in value }
        }
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: output)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth = endpoint.auth { request.setValue(auth, forHTTPHeaderField: "Authorization") }
        return request
    }

    func send(config: BarkConfiguration) async throws {
        let request = try self.request(config: config)
        let response: (bytes: Data, status: Int)
        do { response = try await UsageTransport.shared.fetch(request, limit: 65_536) }
        catch let error as URLError {
            if [.serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                .serverCertificateNotYetValid, .secureConnectionFailed].contains(error.code) { throw BarkError.certificate }
            throw BarkError.network
        } catch { throw BarkError.network }
        let body = try? JSONSerialization.jsonObject(with: response.bytes) as? [String: Any]
        let code = response.status == 200 ? body?["code"] as? Int ?? 0 : response.status
        switch code {
        case 200: break
        case 400, 410: throw BarkError.device
        case 401, 403: throw BarkError.credentials
        case 404, 405: throw BarkError.endpoint
        default: throw BarkError.server
        }
    }
}

@MainActor final class NotificationEnvironment {
    private var stopped = true
    private var asleep = false
    private var locked = false
    private(set) var away = false
    private(set) var quiet = false
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private static let activityEvents: [CGEventType] = [.mouseMoved, .keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel, .flagsChanged]

    func start() {
        guard stopped else { return }
        stopped = false
        locked = (CGSessionCopyCurrentDictionary() as? [String:Any])?["CGSSessionScreenIsLocked"] as? Bool == true
        asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.asleep = true }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.asleep = false }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, .init("com.apple.screenIsLocked")) { $0.locked = true }
        observe(distributed, .init("com.apple.screenIsUnlocked")) { $0.locked = false }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, action: @escaping (NotificationEnvironment) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                if let self { action(self) }
            }
        }
        tokens.append((center, token))
    }

    func stop() {
        for (center, token) in tokens { center.removeObserver(token) }
        tokens.removeAll()
        stopped = true
    }

    func update(_ preferences: UsagePreferences) {
        away = locked || asleep || Self.activityEvents.allSatisfy {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) >= 120
        }
        quiet = (preferences.quietWhenLocked && (locked || asleep)) ||
            (preferences.quietDuringFocus && Self.focusAuthorized && INFocusStatusCenter.default.focusStatus.isFocused == true) ||
            (preferences.quietDuringScreenSharing && Self.captured) ||
            (preferences.quietInFullscreen && Self.fullscreen)
    }

    private static var captured: Bool {
        if NSApp?.windows.contains(where: { $0.hasActiveWindowSharingSession }) == true { return true }
        if NSScreen.screens.contains(where: { screen in
            guard let display = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayIsInMirrorSet(display.uint32Value) != 0
        }) { return true }
        return false
    }

    private static var fullscreen: Bool {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        let displays = NSScreen.screens.map { FullscreenGeometry($0) }
        return windows.contains { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  window[kCGWindowLayer as String] as? Int == 0,
                  (window[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
                  let dimensions = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dimensions as CFDictionary) else { return false }
            return displays.contains { $0.matches(bounds, foreground: true) }
        }
    }

    static var focusAuthorized: Bool {
        guard Bundle.main.object(forInfoDictionaryKey: "NSFocusStatusUsageDescription") != nil else { return false }
        return INFocusStatusCenter.default.authorizationStatus == .authorized
    }

    static func requestFocus() async -> Bool {
        guard Bundle.main.object(forInfoDictionaryKey: "NSFocusStatusUsageDescription") != nil else { return false }
        if focusAuthorized { return true }
        return await INFocusStatusCenter.default.requestAuthorization() == .authorized
    }

    static var canPostBanners: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    static func requestBanners() async -> Bool {
        guard canPostBanners else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) == true
    }

    static func postBanner(id: String, title: String, body: String) {
        guard canPostBanners else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            guard (await center.notificationSettings()).authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
}
