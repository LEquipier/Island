import Foundation
import Network
import CryptoKit
import IslandCore

enum CompanionFailure: Error, Equatable, LocalizedError {
    case incompatible, invalidAddress, badInvitation, expired, approvalRequired, closed, connection, denied
    case unsupported, invalidFrame, fileUnavailable, invalidFolder, storage, tooLarge, changed, busy

    var errorDescription: String? {
        switch self {
        case .incompatible: return IslandText.t("版本不兼容，请更新两端的 Island。", "The two versions of Island are incompatible.")
        case .invalidAddress: return IslandText.t("请选择同一局域网中的 Mac 地址。", "Choose a Mac on the same local network.")
        case .badInvitation: return IslandText.t("未识别此二维码，请扫描 Mac 上的 Island 配对码。", "Scan the pairing code shown by Island on your Mac.")
        case .expired: return IslandText.t("配对码已过期，请在 Mac 上重新生成。", "This pairing code expired. Generate a new one on your Mac.")
        case .approvalRequired: return IslandText.t("请在 Mac 上核对验证码并允许连接。", "Check the code on your Mac and approve this connection.")
        case .closed: return IslandText.t("连接已断开。", "Connection closed.")
        case .connection: return IslandText.t("连接失败，请检查同一 Wi-Fi、局域网权限和 Mac 连接开关。", "Check Wi-Fi, Local Network access and the connection switch on your Mac.")
        case .denied: return IslandText.t("Mac 没有允许此次操作。", "Your Mac did not authorize this action.")
        case .unsupported: return IslandText.t("此操作请在 Mac 上完成。", "Complete this action on your Mac.")
        case .invalidFrame: return IslandText.t("连接收到无法识别的数据。", "The connection received an invalid message.")
        case .fileUnavailable: return IslandText.t("文件已变化、未授权或不支持预览。", "The file changed, isn't shared or can't be previewed.")
        case .invalidFolder: return IslandText.t("请选择一个普通项目目录，不能选择主目录、上级目录、隐藏目录或符号链接。", "Choose a project folder. Home, parent and hidden folders and symbolic links aren't allowed.")
        case .storage: return IslandText.t("无法安全保存配对信息，请解锁设备后重试。", "Couldn't save pairing information securely. Unlock your device and try again.")
        case .tooLarge: return IslandText.t("内容超出大小限制，请在 Mac 上查看。", "This item is too large. View it on your Mac.")
        case .changed: return IslandText.t("请求已结束或发生变化，请刷新后重试。", "The request ended or changed. Refresh and try again.")
        case .busy: return IslandText.t("操作仍在处理中，请稍后再试。", "An action is still in progress.")
        }
    }
}

enum PrivateLink {
    /// Keep the pairing code independent of system URL handlers, browsers and proxy settings.
    static func address(_ raw: String, allowLoopback: Bool = false) -> IPv4Address? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ value in
            guard let number = UInt8(value) else { return false }
            return String(number) == value
        }), let address = IPv4Address(raw) else { return nil }
        let bytes = Array(address.rawValue)
        guard bytes.count == 4 else { return nil }
        if allowLoopback && address == .loopback { return address }
        guard bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
                (bytes[0] == 192 && bytes[1] == 168) else { return nil }
        return address
    }

    static func name(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.prefix(60).filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var secret: Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
}

struct CompanionInvite: Codable, Equatable, Sendable {
    let version: Int
    let id: UUID
    let host: String
    let port: UInt16
    let name: String
    let secret: Data
    let expiresAt: Date

    init(id: UUID = UUID(), host: String, port: UInt16, name: String, secret: Data, expiresAt: Date) {
        self.version = 1
        self.id = id
        self.host = host
        self.port = port
        self.name = PrivateLink.name(name)
        self.secret = secret
        self.expiresAt = expiresAt
    }

    func encode() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return "ISLAND-PAIR-1:" + data.base64EncodedString()
    }

    static func parse(_ value: String, now: Date = .now) throws -> Self {
        let prefix = "ISLAND-PAIR-1:"
        guard value.hasPrefix(prefix), value.utf8.count <= 1600,
              let data = Data(base64Encoded: String(value.dropFirst(prefix.count))),
              let invite = try? JSONDecoder().decode(Self.self, from: data),
              invite.version == 1, invite.secret.count == 32, invite.port >= 1024,
              !invite.name.isEmpty, PrivateLink.name(invite.name) == invite.name else { throw CompanionFailure.badInvitation }
        guard PrivateLink.address(invite.host) != nil else { throw CompanionFailure.invalidAddress }
        let seconds = invite.expiresAt.timeIntervalSince(now)
        guard seconds > 0, seconds <= 180 else { throw CompanionFailure.expired }
        return invite
    }
}

/// Long-term secrets only travel once, over the authenticated pairing channel.
/// They are stored in the Keychain and never included in ordinary preference files.
struct CompanionEnrollment: Codable, Equatable, Sendable {
    let id: UUID
    let host: String
    let port: UInt16
    let name: String
    let secret: Data
}

struct CompanionProposal: Codable, Equatable, Sendable {
    let invitationID: UUID
    let name: String
    let confirmation: String

    var valid: Bool {
        !name.isEmpty && PrivateLink.name(name) == name && confirmation.utf8.count == 6 &&
            confirmation.utf8.allSatisfy { (48...57).contains($0) }
    }
}

struct PhoneDocument: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case text, image, pdf }
    let id: UUID
    let name: String
    let kind: Kind
    let size: Int
}

struct PhonePreview: Codable, Equatable, Sendable {
    let file: PhoneDocument
    let bytes: Data
}

struct PhoneTurn: Codable, Equatable, Sendable {
    let at: Date
    let prompt: String
    let message: String
}

struct PhoneTask: Codable, Equatable, Sendable {
    let title: String
    let status: String
}

struct PhoneSession: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let agent: String
    let agentName: String
    let project: String
    let title: String
    let phase: IslandPhase
    let updated: Date
    let pinned: Bool
    let unread: Bool
    var model = ""
    var tool = ""
    var contextPercent: Int?
    var prompt = ""
    var message = ""
    var command = ""
    var plan = ""
    var diff = ""
    var tasks: [PhoneTask] = []
    var history: [PhoneTurn] = []
    var questions: [IslandQuestion] = []
    var documents: [PhoneDocument] = []
    var permit: UUID?
    var deadline: Date?
    var canReply = false
    var canFollowUp = false
    var remote = false

    var needsAttention: Bool { phase.interactive || phase == .waiting }
}

struct PhoneSnapshot: Codable, Equatable, Sendable {
    let deviceName: String
    let detailsEnabled: Bool
    let filesEnabled: Bool
    let sessions: [PhoneSession]
    let totalCount: Int
}

struct PhoneAction: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case reply, followUp, preview }
    var id = UUID()
    let kind: Kind
    let session: UUID
    let permit: UUID
    var reply: IslandReply?
    var text = ""
    var document: UUID?
}

struct PhoneReceipt: Codable, Equatable, Sendable {
    let actionID: UUID
    let success: Bool
    let message: String
    var preview: PhonePreview?
}

/// Associated values make incompatible requests impossible to encode by accident.
enum PeerPacket: Codable, Equatable, Sendable {
    case propose(CompanionProposal)
    case paired(CompanionEnrollment)
    case rejected
    case join(UUID)
    case snapshot(PhoneSnapshot)
    case action(PhoneAction)
    case receipt(PhoneReceipt)
    case refresh
    case ping
    case pong
    case revoked
}

enum PeerFrame {
    static let upLimit = 96 * 1024
    static let downLimit = 4 * 1024 * 1024

    static func frame(_ packet: PeerPacket, maximum: Int) throws -> Data {
        let payload = try JSONEncoder().encode(packet)
        guard payload.count <= maximum, payload.count <= Int(UInt32.max) else { throw CompanionFailure.tooLarge }
        var length = UInt32(payload.count).bigEndian
        var result = withUnsafeBytes(of: &length) { Data($0) }
        result.append(payload)
        return result
    }

    static func length(_ prefix: Data, maximum: Int) throws -> Int {
        guard prefix.count == 4 else { throw CompanionFailure.invalidFrame }
        let n = prefix.reduce(0) { ($0 << 8) | Int($1) }
        guard n > 0, n <= maximum else { throw CompanionFailure.invalidFrame }
        return n
    }
}
