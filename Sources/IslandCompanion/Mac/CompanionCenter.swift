#if os(macOS)
import AppKit
import Combine
import Foundation
import Darwin
import Network
import IslandCore

struct LANAddress: Equatable, Identifiable, Sendable {
    var id: String { ip }
    let interface: String
    let ip: String

    static func current() -> [LANAddress] {
        var result = [LANAddress]()
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var next = first
        while let value = next?.pointee {
            next = value.ifa_next
            guard let address = value.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  value.ifa_flags & UInt32(IFF_UP) != 0, value.ifa_flags & UInt32(IFF_RUNNING) != 0,
                  value.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
            let interface = String(cString: value.ifa_name)
            guard interface.hasPrefix("en") else { continue }
            var ip = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &ip, socklen_t(ip.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: ip)
            if PrivateLink.address(text) != nil && !result.contains(where: { $0.ip == text }) {
                result.append(Self(interface: interface, ip: text))
            }
        }
        return result.sorted { $0.interface.localizedStandardCompare($1.interface) == .orderedAscending }
    }
}

struct PairedPhone: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let port: UInt16
    let pairedAt: Date
    var access = PhoneAccess()
}

struct CompanionPreferences: Codable, Equatable {
    var enabled = false
    var host = ""
    var devices: [PairedPhone] = []
    var projects: [SharedProject] = []

    static func load(root: URL) -> Self {
        let file = root.appendingPathComponent("companion.json")
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_size <= 160 * 1024, info.st_mode & 0o022 == 0,
              let data = try? Data(contentsOf: file),
              var result = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        var seen = Set<UUID>()
        result.devices = result.devices.filter { seen.insert($0.id).inserted && $0.port > 1023 }
        return result
    }

    func save(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw CompanionFailure.storage
        }
        let file = root.appendingPathComponent("companion.json")
        try JSONEncoder().encode(self).write(to: file, options: [.atomic])
        guard chmod(file.path, 0o600) == 0 else { throw CompanionFailure.storage }
    }
}

@MainActor private final class LivePhone {
    let channel: PeerChannel
    var board = CompanionBoard()
    var lastPing = Date()
    var lastRenewal = Date()
    var busy = false
    init(_ channel: PeerChannel) { self.channel = channel }
}

/// Instantiation and start() are passive until the Mac owner explicitly enables the feature.
/// Each paired device has its own listener, PSK, sharing choices and expiring action permits.
@MainActor public final class CompanionCenter: ObservableObject {
    public var onReply: ((String, String, IslandReply) -> Bool)?
    public var onFollowUp: ((IslandEvent, String) async throws -> String)?
    public var canFollowUp: ((IslandEvent) -> Bool)?

    @Published private(set) var preferences: CompanionPreferences
    @Published private(set) var addresses: [LANAddress] = []
    @Published private(set) var selectedAddress = ""
    @Published private(set) var invitation: CompanionInvite?
    @Published private(set) var proposal: CompanionProposal?
    @Published private(set) var pendingConnection = false
    @Published private(set) var activeIDs = Set<UUID>()
    @Published private(set) var errorText = ""
    @Published private(set) var unavailable = Set<UUID>()

    public var enabled: Bool { preferences.enabled }
    public var connectedCount: Int { activeIDs.count }
    public var pairedCount: Int { preferences.devices.count }
    var computerName: String {
        let raw = ProcessInfo.processInfo.hostName
        let short = PrivateLink.name(raw.components(separatedBy: ".").first ?? raw)
        return short.isEmpty ? "Mac" : short
    }

    private let root: URL
    private let vault: CompanionSecrets
    private let addressProvider: () -> [LANAddress]
    private let useTestLoopback: Bool
    private var started = false
    private var sessions = [IslandSession]()
    private var listeners: [UUID: PeerListener] = [:]
    private var handshakes: [UUID: PeerChannel] = [:]
    private var connected: [UUID: LivePhone] = [:]
    private var invitationListener: PeerListener?
    private var provisionalListener: PeerListener?
    private var pairingChannel: PeerChannel?
    private var expiryTask: Task<Void, Never>?
    private var broadcast: Task<Void, Never>?
    private var inFlight = Set<String>()
    private var networkMonitor: NWPathMonitor?

    public convenience init(root: URL = IslandPaths.root) {
        self.init(root: root, secrets: PairingStore(), addressProvider: LANAddress.current, loopbackForTesting: false)
    }

    init(root: URL, secrets: CompanionSecrets, addressProvider: @escaping () -> [LANAddress], loopbackForTesting: Bool) {
        self.root = root
        self.vault = secrets
        self.addressProvider = addressProvider
        self.useTestLoopback = loopbackForTesting
        self.preferences = CompanionPreferences.load(root: root)
    }

    public func start() {
        guard !started else { return }
        started = true
        if enabled { activateLink() }
    }

    public func stop() {
        started = false
        closeLink()
        sessions = []
    }

    public func update(_ sessions: [IslandSession]) {
        self.sessions = sessions
        guard started && enabled && !connected.isEmpty else { return }
        // Coalesce updates without starving a continuously streaming turn.
        guard broadcast == nil else { return }
        broadcast = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.broadcast = nil
            self.pushAll()
        }
    }

    func setEnabled(_ enabled: Bool) {
        if !enabled { closeLink() }
        preferences.enabled = enabled
        do {
            try preferences.save(root: root)
            errorText = ""
            if enabled && started { activateLink() }
        } catch {
            preferences.enabled = false
            closeLink()
            errorText = CompanionFailure.storage.localizedDescription
        }
    }

    func setAccess(_ value: PhoneAccess, id: UUID) {
        guard let index = preferences.devices.firstIndex(where: { $0.id == id }) else { return }
        var access = value
        access.normalize()
        let previous = preferences.devices[index].access
        preferences.devices[index].access = access
        do { try preferences.save(root: root) }
        catch {
            preferences.devices[index].access = previous
            errorText = CompanionFailure.storage.localizedDescription
            return
        }
        connected[id]?.board.invalidate()
        push(id)
    }

    func revoke(_ id: UUID) {
        guard preferences.devices.contains(where: { $0.id == id }) else { return }
        listeners.removeValue(forKey: id)?.stop()
        connected.removeValue(forKey: id)?.channel.send(.revoked, closeAfter: true)
        activeIDs.remove(id)
        unavailable.remove(id)
        preferences.devices.removeAll { $0.id == id }
        do { try vault.remove(id) } catch { errorText = CompanionFailure.storage.localizedDescription }
        do { try preferences.save(root: root) } catch { errorText = CompanionFailure.storage.localizedDescription }
    }

    func addFolder(_ folder: URL) {
        do {
            let project = try SharedProject(folder)
            guard !preferences.projects.contains(where: { $0.path == project.path }) else { return }
            var next = preferences
            next.projects.append(project)
            try next.save(root: root)
            preferences = next
            errorText = ""
            pushAll()
        } catch { errorText = (error as? CompanionFailure ?? .invalidFolder).localizedDescription }
    }

    func removeFolder(_ id: UUID) {
        preferences.projects.removeAll { $0.id == id }
        do { try preferences.save(root: root) }
        catch { errorText = CompanionFailure.storage.localizedDescription }
        for peer in connected.values { peer.board.invalidate() }
        pushAll()
    }

    func clearError() { errorText = "" }

    private func activateLink() {
        guard enabled && started else { return }
        refreshAddresses()
        if networkMonitor == nil && !useTestLoopback {
            let monitor = NWPathMonitor()
            networkMonitor = monitor
            monitor.pathUpdateHandler = { [weak self] _ in
                DispatchQueue.main.async { self?.refreshAddresses() }
            }
            monitor.start(queue: DispatchQueue(label: "island.companion.addresses", qos: .utility))
        }
    }

    func refreshAddresses(preferred: String? = nil) {
        guard started && enabled else { return }
        addresses = addressProvider()
        let candidate = preferred ?? preferences.host
        let chosen = addresses.first(where: { $0.ip == candidate })?.ip ?? addresses.first?.ip ?? ""
        if preferred != nil {
            preferences.host = chosen
            do { try preferences.save(root: root) } catch { errorText = CompanionFailure.storage.localizedDescription }
        }
        if selectedAddress != chosen {
            closeServices()
            selectedAddress = chosen
        }
        guard !chosen.isEmpty else { return }
        for device in preferences.devices where listeners[device.id] == nil { resume(device) }
    }

    private func resume(_ phone: PairedPhone) {
        do {
            let key = try vault.read(phone.id)
            let listener = try PeerListener(host: selectedAddress, port: phone.port, id: phone.id, secret: key,
                                            loopbackForTesting: useTestLoopback)
            listeners[phone.id] = listener
            listener.start(ready: { [weak self] _ in
                self?.unavailable.remove(phone.id)
            }, accepted: { [weak self] channel in
                self?.accept(channel, assignedTo: phone.id)
            }, failure: { [weak self] in
                self?.listenerFailed(phone.id)
            })
        } catch {
            unavailable.insert(phone.id)
            errorText = (error as? CompanionFailure ?? .connection).localizedDescription
        }
    }

    private func listenerFailed(_ id: UUID) {
        listeners.removeValue(forKey: id)?.stop()
        unavailable.insert(id)
        errorText = CompanionFailure.connection.localizedDescription
    }

    func beginPairing() {
        guard enabled && started else { return }
        cancelPairing()
        guard !selectedAddress.isEmpty else { errorText = CompanionFailure.invalidAddress.localizedDescription; return }
        let key = PrivateLink.secret
        let id = UUID()
        do {
            let listener = try PeerListener(host: selectedAddress, id: id, secret: key, loopbackForTesting: useTestLoopback)
            invitationListener = listener
            pendingConnection = true
            errorText = ""
            listener.start(ready: { [weak self] port in
                guard let self, self.invitation == nil else { return }
                self.invitation = CompanionInvite(id: id, host: self.selectedAddress, port: port,
                                                   name: self.computerName, secret: key, expiresAt: Date().addingTimeInterval(120))
                self.pendingConnection = false
            }, accepted: { [weak self] channel in
                self?.accept(channel, assignedTo: nil)
            }, failure: { [weak self] in
                self?.cancelPairing()
                self?.errorText = CompanionFailure.connection.localizedDescription
            })
            expiryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled else { return }
                self?.cancelPairing()
                self?.errorText = CompanionFailure.expired.localizedDescription
            }
        } catch { errorText = CompanionFailure.connection.localizedDescription }
    }

    func cancelPairing() {
        expiryTask?.cancel()
        expiryTask = nil
        invitation = nil
        proposal = nil
        pendingConnection = false
        invitationListener?.stop()
        invitationListener = nil
        provisionalListener?.stop()
        provisionalListener = nil
        pairingChannel?.send(.rejected, closeAfter: true)
        pairingChannel = nil
    }

    func approvePairing() {
        guard enabled, started, let proposal, let invitation, invitation.id == proposal.invitationID,
              invitation.expiresAt > Date(), pairingChannel != nil, provisionalListener == nil else {
            cancelPairing()
            errorText = CompanionFailure.expired.localizedDescription
            return
        }
        let id = UUID()
        let key = PrivateLink.secret
        do {
            let listener = try PeerListener(host: selectedAddress, id: id, secret: key, loopbackForTesting: useTestLoopback)
            provisionalListener = listener
            pendingConnection = true
            listener.start(ready: { [weak self] port in
                self?.commitEnrollment(id: id, key: key, port: port, invitationID: invitation.id)
            }, accepted: { [weak self] channel in self?.accept(channel, assignedTo: id) },
                           failure: { [weak self] in
                if self?.listeners[id] != nil { self?.listenerFailed(id) }
                else {
                    self?.cancelPairing()
                    self?.errorText = CompanionFailure.connection.localizedDescription
                }
            })
        } catch {
            cancelPairing()
            errorText = CompanionFailure.connection.localizedDescription
        }
    }

    private func commitEnrollment(id: UUID, key: Data, port: UInt16, invitationID: UUID) {
        guard enabled, started, let channel = pairingChannel, let proposal, let listener = provisionalListener,
              let invite = invitation, invite.id == invitationID, invite.expiresAt > Date(), proposal.invitationID == invite.id else { return }
        let phone = PairedPhone(id: id, name: proposal.name, port: port, pairedAt: Date())
        do {
            try vault.insert(key, id: id)
            var next = preferences
            next.devices.append(phone)
            do { try next.save(root: root) }
            catch {
                try? vault.remove(id)
                throw error
            }
            preferences = next
            listeners[id] = listener
            provisionalListener = nil
            pairingChannel = nil
            let enrollment = CompanionEnrollment(id: id, host: selectedAddress, port: port, name: computerName, secret: key)
            channel.send(.paired(enrollment), closeAfter: true)
            cancelPairing()
        } catch {
            cancelPairing()
            errorText = CompanionFailure.storage.localizedDescription
        }
    }

    private func accept(_ channel: PeerChannel, assignedTo device: UUID?) {
        guard started && enabled, handshakes.count < 6 else { channel.close(); return }
        handshakes[channel.id] = channel
        channel.start(ready: {}, packet: { [weak self, weak channel] packet in
            guard let self, let channel else { return }
            self.receive(packet, from: channel, device: device)
        }, closed: { [weak self, weak channel] _ in
            guard let self, let channel else { return }
            self.handshakes[channel.id] = nil
            if self.pairingChannel === channel { self.cancelPairing() }
            if let device, self.connected[device]?.channel === channel {
                self.connected[device] = nil
                self.activeIDs.remove(device)
            }
        })
        Task { [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, let channel, self.handshakes.removeValue(forKey: channel.id) != nil else { return }
            channel.close()
        }
    }

    private func receive(_ packet: PeerPacket, from channel: PeerChannel, device: UUID?) {
        guard started && enabled else { channel.close(); return }
        guard let device else {
            guard handshakes[channel.id] != nil, case .propose(let request) = packet, request.valid, pairingChannel == nil,
                  proposal == nil, let invitation, invitation.id == request.invitationID, invitation.expiresAt > .now else {
                channel.close()
                return
            }
            handshakes.removeValue(forKey: channel.id)
            invitationListener?.stop()
            invitationListener = nil
            pairingChannel = channel
            proposal = request
            return
        }
        guard let pairing = preferences.devices.first(where: { $0.id == device }) else { channel.close(); return }
        if handshakes.removeValue(forKey: channel.id) != nil {
            guard case .join(let id) = packet, id == device else { channel.close(); return }
            connected[device]?.channel.close()
            connected[device] = LivePhone(channel)
            activeIDs.insert(device)
            push(device)
            return
        }
        guard let peer = connected[device], peer.channel === channel else { channel.close(); return }
        switch packet {
        case .refresh: push(device)
        case .ping:
            peer.lastPing = Date()
            channel.send(.pong)
            if Date().timeIntervalSince(peer.lastRenewal) >= 45 { push(device) }
        case .action(let action):
            do {
                if peer.busy { throw CompanionFailure.busy }
                let target = try peer.board.accept(action, sessions: sessions, access: pairing.access, projects: preferences.projects)
                perform(target, action: action, phone: pairing, peer: peer)
            } catch {
                reject(action.id, error: error, peer: peer)
                push(device)
            }
        default: channel.close()
        }
    }

    private func perform(_ target: AcceptedAction, action: PhoneAction, phone: PairedPhone, peer: LivePhone) {
        switch target {
        case .reply(let event, let requestID, let reply):
            guard let onReply, onReply(event.key, requestID, reply) else {
                reject(action.id, error: CompanionFailure.changed, peer: peer)
                push(phone.id)
                return
            }
            for other in connected.values { other.board.invalidateAction(for: event) }
            peer.channel.send(.receipt(.init(actionID: action.id, success: true, message: IslandText.t("已提交", "Submitted"))))
            pushAll()
        case .followUp(let event, let text):
            guard let onFollowUp, canFollowUp?(event) == true, inFlight.insert(event.key).inserted else {
                reject(action.id, error: CompanionFailure.unsupported, peer: peer)
                return
            }
            for other in connected.values { other.board.invalidateAction(for: event) }
            pushAll()
            peer.busy = true
            Task { [weak self, weak peer] in
                guard let self else { return }
                defer { self.inFlight.remove(event.key); peer?.busy = false; self.pushAll() }
                guard let peer, self.authorized(phone, peer: peer) else { return }
                do {
                    let answer = try await onFollowUp(event, text)
                    guard self.authorized(phone, peer: peer) else { return }
                    peer.channel.send(.receipt(.init(actionID: action.id, success: true, message: PhonePrivacy.safe(answer, limit: 4800))))
                } catch { self.reject(action.id, error: error, peer: peer) }
            }
        case .preview(let permit):
            peer.busy = true
            Task { [weak self, weak peer] in
                guard let self, let peer else { return }
                defer { peer.busy = false }
                guard self.authorized(phone, peer: peer), self.preferences.projects.contains(permit.project) else { return }
                do {
                    let data = try await Task.detached(priority: .utility) { try CompanionFiles.preview(permit) }.value
                    guard self.authorized(phone, peer: peer), self.preferences.projects.contains(permit.project),
                          peer.board.validPreview(action, sessions: self.sessions, permit: permit) else { throw CompanionFailure.changed }
                    peer.channel.send(.receipt(.init(actionID: action.id, success: true, message: "", preview: data)))
                } catch { self.reject(action.id, error: error, peer: peer) }
            }
        }
    }

    private func authorized(_ phone: PairedPhone, peer: LivePhone) -> Bool {
        enabled && started && connected[phone.id] === peer && preferences.devices.contains(phone)
    }

    private func reject(_ id: UUID, error: Error, peer: LivePhone) {
        // Errors from integrations can contain paths or tool output. Never send them verbatim.
        let reason = (error as? CompanionFailure ?? .denied).localizedDescription
        peer.channel.send(.receipt(.init(actionID: id, success: false, message: reason)))
    }

    private func push(_ device: UUID) {
        guard enabled && started, let peer = connected[device],
              let settings = preferences.devices.first(where: { $0.id == device }) else { return }
        let snapshot = peer.board.snapshot(sessions, name: computerName, access: settings.access, projects: preferences.projects,
                                          allowFollowUp: { [self] event in
            onFollowUp != nil && !inFlight.contains(event.key) && canFollowUp?(event) == true
        }, replyHandler: onReply != nil)
        peer.lastRenewal = Date()
        peer.channel.send(.snapshot(snapshot))
    }

    private func pushAll() {
        for id in Array(connected.keys) { push(id) }
    }

    private func closeServices() {
        cancelPairing()
        for listener in listeners.values { listener.stop() }
        for channel in handshakes.values { channel.close() }
        for peer in connected.values { peer.channel.close() }
        handshakes.removeAll()
        connected.removeAll()
        listeners.removeAll()
        activeIDs.removeAll()
        unavailable.removeAll()
        broadcast?.cancel()
        broadcast = nil
    }

    private func closeLink() {
        closeServices()
        selectedAddress = ""
        addresses = []
        networkMonitor?.cancel()
        networkMonitor = nil
    }
}
#endif
