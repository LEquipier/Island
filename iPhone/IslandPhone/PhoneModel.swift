import Foundation
import SwiftUI
import UIKit
import IslandCore

func words(_ chinese: String, _ english: String) -> String { IslandText.t(chinese, english) }

struct SavedMac: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
    var host: String
    let port: UInt16
}

enum PhoneState: Equatable {
    case disconnected, pairing, joining, connected, demo
}

struct PhoneNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

extension PhonePreview: Identifiable {
    var id: UUID { file.id }
}

extension CompanionInvite: Identifiable {}

@MainActor final class PhoneModel: ObservableObject {
    @Published private(set) var state: PhoneState = .disconnected
    @Published private(set) var macs: [SavedMac] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var snapshot: PhoneSnapshot?
    @Published private(set) var confirmation = ""
    @Published private(set) var pairingName = ""
    @Published private(set) var pending: PhoneAction?
    @Published private(set) var lastAnswer: [UUID: String] = [:]
    @Published var notice: PhoneNotice?
    @Published var preview: PhonePreview?
    @Published var invite: CompanionInvite?
    @Published var path: [UUID] = []
    @Published var scannerVisible = false
    @Published var deviceListVisible = false
    @Published private(set) var statusText = ""
    private var channel: PeerChannel?
    private var heartbeat: Task<Void, Never>?
    private var actionWait: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryCount = 0
    private var paused = false
    private var manualDisconnect = false
    private var lastUpdate = Date.distantPast
    private let vault = PairingStore()
    private let savedMacsKey = "PairedMacs"
    private let activeKey = "ActiveMac"

    var sessions: [PhoneSession] { snapshot?.sessions ?? [] }
    var selectedMac: SavedMac? { macs.first { $0.id == selectedID } }
    var isDemo: Bool { state == .demo }
    var live: Bool { state == .connected || isDemo }

    init() {
        if let data = UserDefaults.standard.data(forKey:savedMacsKey),
           let value = try? JSONDecoder().decode([SavedMac].self,from:data) {
            macs = value.filter { PrivateLink.address($0.host) != nil && $0.port >= 1024 }
        }
        if let id = UserDefaults.standard.string(forKey:activeKey).flatMap(UUID.init(uuidString:)), macs.contains(where:{$0.id == id}) {
            selectedID = id
        } else { selectedID = macs.first?.id }
        #if DEBUG && targetEnvironment(simulator)
        if let screen = ProcessInfo.processInfo.environment["ISLAND_PHONE_PREVIEW"], !screen.isEmpty {
            if screen == "welcome" { manualDisconnect = true; return }
            sample()
            if let selected = sessions.first(where: { $0.phase.rawValue == screen }) { path = [selected.id] }
        }
        #endif
    }

    func resume() {
        paused = false
        if !manualDisconnect && channel == nil && !isDemo, let mac = selectedMac { connect(mac) }
    }

    func suspend() {
        paused = true
        if !isDemo {
            if pending != nil { statusText = words("已断开，请在 Mac 上确认上一条操作的结果。", "Disconnected. Check the last action on your Mac.") }
            disconnect()
        }
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(macs), forKey:savedMacsKey)
        UserDefaults.standard.set(selectedID?.uuidString, forKey:activeKey)
    }

    func scanned(_ value: String) {
        scannerVisible = false
        Task { [weak self] in
            try? await Task.sleep(for:.milliseconds(350))
            guard let self, !self.paused else { return }
            do { self.invite = try CompanionInvite.parse(value) }
            catch { self.failure(error) }
        }
    }

    func pair(_ invitation: CompanionInvite) {
        guard invitation.expiresAt > .now else { failure(CompanionFailure.expired); return }
        disconnect()
        manualDisconnect = false
        state = .pairing
        pairingName = invitation.name
        statusText = words("正在建立加密连接…", "Establishing a secure connection…")
        let code = String(format:"%06d",Int.random(in:0..<1_000_000))
        let device = PrivateLink.name(UIDevice.current.name)
        do {
            let link = try PeerChannel.dial(host:invitation.host,port:invitation.port,id:invitation.id,secret:invitation.secret)
            channel = link
            link.start(ready:{ [weak self, weak link] in
                guard let self, let link, self.channel === link else { return }
                link.send(.propose(.init(invitationID:invitation.id,name:device.isEmpty ? "iPhone" : device,confirmation:code)))
                self.confirmation = code
                self.statusText = CompanionFailure.approvalRequired.localizedDescription
            }, packet:{ [weak self, weak link] packet in
                guard let self, let link, self.channel === link else { return }
                switch packet {
                case .paired(let enrollment):
                    guard enrollment.host == invitation.host, enrollment.port >= 1024, enrollment.id != invitation.id,
                          enrollment.secret.count == 32, enrollment.secret != invitation.secret,
                          enrollment.name == invitation.name, invitation.expiresAt > .now else {
                        self.failure(CompanionFailure.badInvitation)
                        self.disconnect()
                        return
                    }
                    do {
                        try self.vault.insert(enrollment.secret,id:enrollment.id)
                        let mac = SavedMac(id:enrollment.id,name:enrollment.name,host:enrollment.host,port:enrollment.port)
                        self.macs.append(mac)
                        self.connect(mac)
                    } catch { self.failure(error); self.disconnect() }
                case .rejected:
                    self.failure(CompanionFailure.denied)
                    self.disconnect()
                default:
                    self.failure(CompanionFailure.invalidFrame)
                    self.disconnect()
                }
            }, closed:{ [weak self, weak link] error in
                guard let self, let link, self.channel === link else { return }
                self.disconnect()
                self.failure(error)
            })
            heartbeat = Task { [weak self] in
                try? await Task.sleep(for:.seconds(max(0,invitation.expiresAt.timeIntervalSinceNow)))
                guard !Task.isCancelled, let self, self.state == .pairing else { return }
                self.disconnect()
                self.failure(CompanionFailure.expired)
            }
        } catch { disconnect(); failure(error) }
    }

    func connect(_ mac: SavedMac) {
        guard !paused else { return }
        disconnect()
        selectedID = mac.id
        manualDisconnect = false
        persist()
        state = .joining
        statusText = words("正在连接 \(mac.name)…", "Connecting to \(mac.name)…")
        do {
            let secret = try vault.read(mac.id)
            let link = try PeerChannel.dial(host:mac.host,port:mac.port,id:mac.id,secret:secret)
            channel = link
            lastUpdate = Date()
            link.start(ready:{ [weak self, weak link] in
                guard let self, let link, self.channel === link else { return }
                link.send(.join(mac.id))
            }, packet:{ [weak self, weak link] packet in
                guard let self, let link, self.channel === link else { return }
                self.receive(packet)
            }, closed:{ [weak self, weak link] reason in
                guard let self, let link, self.channel === link else { return }
                self.disconnected(reason)
            })
            heartbeat = Task { [weak self, weak link] in
                while !Task.isCancelled {
                    try? await Task.sleep(for:.seconds(15))
                    guard !Task.isCancelled, let self, let link, self.channel === link else { return }
                    if Date().timeIntervalSince(self.lastUpdate) > 40 { self.disconnected(.connection); return }
                    link.send(.ping)
                }
            }
        } catch { disconnect(); failure(error) }
    }

    private func receive(_ packet: PeerPacket) {
        lastUpdate = Date()
        switch packet {
        case .snapshot(let value):
            state = .connected
            snapshot = value
            if !value.detailsEnabled { lastAnswer.removeAll() }
            if let preview, !value.filesEnabled || !value.sessions.contains(where:{$0.documents.contains(preview.file)}) { self.preview = nil }
            statusText = ""
            retryCount = 0
            path.removeAll { id in !value.sessions.contains(where: { $0.id == id }) }
        case .receipt(let receipt):
            guard let request = pending, request.id == receipt.actionID else { return }
            pending = nil
            actionWait?.cancel()
            if !receipt.success { failure(CompanionFailure.changed, message:receipt.message);return }
            if let data = receipt.preview, request.document == data.file.id,
               sessions.contains(where: { $0.id == request.session && $0.documents.contains(data.file) }) {
                preview = data
            } else if request.kind == .followUp {
                lastAnswer[request.session] = receipt.message
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        case .revoked:
            if let selectedID { forget(selectedID) }
            notice = PhoneNotice(title:words("已取消配对", "Pairing removed"),message:words("请在 Mac 上重新生成配对码。", "Generate another code on the Mac to pair again."))
        case .pong: break
        default: disconnected(.invalidFrame)
        }
    }

    func manualClose() {
        manualDisconnect = true
        disconnect()
        statusText = ""
        retryCount = 0
    }

    private func disconnected(_ reason: CompanionFailure) {
        let request = pending != nil
        disconnect()
        statusText = request ? words("连接中断，操作未重试。请在 Mac 上确认结果。", "Disconnected. Check your Mac before trying again.") : reason.localizedDescription
        guard !paused, !manualDisconnect, retryCount < 4, let mac = selectedMac else { return }
        let delay = [2,5,12,30][retryCount]
        retryCount += 1
        retry = Task { [weak self] in
            try? await Task.sleep(for:.seconds(delay))
            guard let self, !Task.isCancelled, !self.paused && !self.manualDisconnect && self.state == .disconnected else { return }
            self.connect(mac)
        }
    }

    private func disconnect() {
        channel?.close()
        channel = nil
        heartbeat?.cancel()
        retry?.cancel()
        actionWait?.cancel()
        heartbeat = nil
        retry = nil
        actionWait = nil
        state = .disconnected
        snapshot = nil
        pairingName = ""
        confirmation = ""
        lastAnswer.removeAll()
        path.removeAll()
        preview = nil
        pending = nil
        invite = nil
    }

    func forget(_ id: UUID) {
        let selected = selectedID == id
        if selected { manualClose() }
        do { try vault.remove(id) } catch { failure(error) }
        macs.removeAll { $0.id == id }
        if selected { selectedID = macs.first?.id }
        persist()
    }

    func updateAddress(_ address: String, for mac: SavedMac) {
        guard PrivateLink.address(address) != nil, let index = macs.firstIndex(where:{$0.id == mac.id}) else {
            failure(CompanionFailure.invalidAddress)
            return
        }
        macs[index].host = address
        persist()
        connect(macs[index])
    }

    func failure(_ error: Error, message: String? = nil) {
        notice = PhoneNotice(title:words("暂时无法完成", "Unable to continue"),message:message ?? error.localizedDescription)
    }

    func refresh() {
        if isDemo { sample(); return }
        channel?.send(.refresh)
    }

    func current(_ id: UUID) -> PhoneSession? { sessions.first { $0.id == id } }

    func send(_ action: PhoneAction) {
        guard pending == nil, live, let item = current(action.session),
              item.permit == action.permit, (item.deadline ?? .distantPast) > .now else {
            failure(CompanionFailure.changed)
            refresh()
            return
        }
        switch action.kind {
        case .reply: guard item.canReply else { failure(CompanionFailure.denied);return }
        case .followUp: guard item.canFollowUp else { failure(CompanionFailure.denied);return }
        case .preview: guard item.documents.contains(where:{ $0.id == action.document }) else { failure(CompanionFailure.fileUnavailable);return }
        }
        if isDemo { simulate(action, item:item);return }
        guard let channel else { failure(CompanionFailure.connection); return }
        pending = action
        channel.send(.action(action))
        actionWait = Task { [weak self] in
            try? await Task.sleep(for:.seconds(action.kind == .followUp ? 240 : 20))
            guard let self, !Task.isCancelled, self.pending?.id == action.id else { return }
            self.pending = nil
            self.notice = PhoneNotice(title:words("尚未收到确认", "No acknowledgement"),
                                     message:words("请在 Mac 上确认操作结果。Island 不会自动重试。", "Check your Mac. Island won't repeat your action automatically."))
            self.refresh()
        }
    }

    func sample() {
        disconnect()
        state = .demo
        manualDisconnect = true
        snapshot = PhoneSamples.board
        statusText = ""
    }

    private func simulate(_ action: PhoneAction, item: PhoneSession) {
        if action.kind == .preview, let doc = item.documents.first(where: { $0.id == action.document }) {
            preview = PhonePreview(file:doc,bytes:Data(PhoneSamples.fileText.utf8))
            return
        }
        if action.kind == .followUp {
            lastAnswer[item.id] = words("这是示例会话。追问仅保留在此界面，没有发送给任何 Agent。", "This is a demo. No agent received the follow-up.")
            return
        }
        let updated = sessions.map { current -> PhoneSession in
            guard current.id == item.id else { return current }
            var mark = PhoneSession(id:current.id,agent:current.agent,agentName:current.agentName,project:current.project,
                                    title:current.title,phase:.completed,updated:.now,pinned:false,unread:false)
            mark.model = current.model
            mark.prompt = current.prompt
            mark.message = action.reply?.action == .deny ? words("已拒绝示例请求。", "Example request denied.") :
                words("示例选择已记录。没有在 Mac 上执行任何操作。", "Example choice recorded. Nothing ran on a Mac.")
            return mark
        }
        snapshot = PhoneSnapshot(deviceName:"MacBook Pro",detailsEnabled:true,filesEnabled:true,sessions:updated,totalCount:updated.count)
    }
}
