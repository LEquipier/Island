import Foundation
import Security
import Network

enum LinkTLS {
    /// A single authenticated TLS suite with ephemeral key exchange and a 256-bit,
    /// device-specific, randomly generated PSK. There is no unencrypted fallback.
    static let suite = UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)
    static func parameters(id: UUID, secret: Data, server: Bool) throws -> NWParameters {
        guard secret.count == 32, let cipher = tls_ciphersuite_t(rawValue: suite) else { throw CompanionFailure.incompatible }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 7
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = secret.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(("island/1/" + id.uuidString).utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_false_start_enabled(options, false)
        sec_protocol_options_append_tls_ciphersuite(options, cipher)
        sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, identity as __DispatchData)
        if server { sec_protocol_options_set_tls_pre_shared_key_identity_hint(options, identity as __DispatchData) }
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.preferNoProxies = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        parameters.includePeerToPeer = false
        if server { parameters.acceptLocalOnly = true }
        return parameters
    }

    static func verified(_ connection: NWConnection) -> Bool {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return false }
        return sec_protocol_metadata_get_negotiated_tls_protocol_version(tls.securityProtocolMetadata) == .TLSv12 &&
            sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata).rawValue == suite
    }
}

/// Every connection has a serial network queue. JSON decode, frame limits and TLS checks
/// happen there. The main actor consumes a packet before the next frame is requested.
final class PeerChannel: @unchecked Sendable {
    typealias Ready = @MainActor @Sendable () -> Void
    typealias Received = @MainActor @Sendable (PeerPacket) -> Void
    typealias Closed = @MainActor @Sendable (CompanionFailure) -> Void
    let id = UUID()
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "island.peer.channel", qos: .userInitiated)
    private let incomingLimit: Int
    private let outgoingLimit: Int
    private var connected = false
    private var stopped = false
    private var inFlight = 0
    private var received: Received?
    private var closed: Closed?

    init(connection: NWConnection, server: Bool) {
        self.connection = connection
        incomingLimit = server ? PeerFrame.upLimit : PeerFrame.downLimit
        outgoingLimit = server ? PeerFrame.downLimit : PeerFrame.upLimit
    }

    static func dial(host: String, port: UInt16, id: UUID, secret: Data, loopbackForTesting: Bool = false) throws -> PeerChannel {
        guard let address = PrivateLink.address(host, allowLoopback: loopbackForTesting),
              port >= 1024, let port = NWEndpoint.Port(rawValue: port) else { throw CompanionFailure.invalidAddress }
        let parameters = try LinkTLS.parameters(id: id, secret: secret, server: false)
        let connection = NWConnection(host: .ipv4(address), port: port, using: parameters)
        return PeerChannel(connection: connection, server: false)
    }

    func start(ready: @escaping Ready, packet: @escaping Received, closed: @escaping Closed) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.received = packet
            self.closed = closed
            self.connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    guard !self.connected else { return }
                    guard LinkTLS.verified(self.connection) else { self.finish(.incompatible); return }
                    self.connected = true
                    DispatchQueue.main.async { ready() }
                    self.receivePrefix()
                case .failed: self.finish(.connection)
                case .cancelled: self.finish(.closed)
                default: break
                }
            }
            self.connection.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 9) { [weak self] in
                if let self, !self.connected { self.finish(.connection) }
            }
        }
    }

    func send(_ message: PeerPacket, closeAfter: Bool = false) {
        queue.async { [self] in
            guard connected, !stopped else { return }
            guard inFlight < 8 else { finish(.busy); return }
            do {
                let data = try PeerFrame.frame(message, maximum: outgoingLimit)
                inFlight += 1
                connection.send(content: data, completion: .contentProcessed { [self] error in
                    inFlight -= 1
                    if error != nil { finish(.connection) }
                    else if closeAfter { finish(.closed) }
                })
            } catch { finish(.tooLarge) }
        }
    }

    func close() { queue.async { [self] in finish(.closed) } }

    private func receivePrefix() {
        guard !stopped else { return }
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, complete, error in
            guard let self, !self.stopped else { return }
            guard error == nil, !complete, let data else { self.finish(.closed); return }
            guard let length = try? PeerFrame.length(data, maximum: self.incomingLimit) else { self.finish(.invalidFrame); return }
            self.receiveBody(length)
        }
    }

    private func receiveBody(_ length: Int) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, complete, error in
            guard let self, !self.stopped else { return }
            guard error == nil, let data, data.count == length, let packet = try? JSONDecoder().decode(PeerPacket.self, from: data),
                  let callback = self.received else { self.finish(.invalidFrame); return }
            DispatchQueue.main.async { [weak self] in
                callback(packet)
                self?.queue.async { [weak self] in
                    if complete { self?.finish(.closed) }
                    else { self?.receivePrefix() }
                }
            }
        }
    }

    private func finish(_ error: CompanionFailure) {
        if stopped { return }
        stopped = true
        connected = false
        connection.stateUpdateHandler = nil
        connection.cancel()
        let callback = closed
        received = nil
        closed = nil
        DispatchQueue.main.async { callback?(error) }
    }

    deinit { connection.cancel() }
}

#if os(macOS)
/// Bind to one specific local interface's private IPv4 address. Never use a wildcard
/// listener. Loopback is available only to the internal test fixture.
@MainActor final class PeerListener {
    let id = UUID()
    private let listener: NWListener
    private let network = DispatchQueue(label: "island.peer.listener", qos: .userInitiated)
    private let loopback: Bool
    private var cancelled = false

    init(host: String, port: UInt16 = 0, id: UUID, secret: Data, loopbackForTesting: Bool = false) throws {
        guard let address = PrivateLink.address(host, allowLoopback: loopbackForTesting),
              port == 0 || port >= 1024 else { throw CompanionFailure.invalidAddress }
        let parameters = try LinkTLS.parameters(id: id, secret: secret, server: true)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        loopback = loopbackForTesting
    }

    func start(ready: @escaping @MainActor @Sendable (UInt16) -> Void,
               accepted: @escaping @MainActor @Sendable (PeerChannel) -> Void,
               failure: @escaping @MainActor @Sendable () -> Void) {
        listener.newConnectionHandler = { [weak self] connection in
            DispatchQueue.main.async {
                guard let self, !self.cancelled, case .hostPort(.ipv4(let address), _) = connection.endpoint,
                      PrivateLink.address(String(address.debugDescription.split(separator: "%").first ?? ""), allowLoopback: self.loopback) != nil
                else { connection.cancel(); return }
                accepted(PeerChannel(connection: connection, server: true))
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                guard let self, !self.cancelled else { return }
                switch state {
                case .ready:
                    guard let port = self.listener.port, port.rawValue >= 1024 else { failure(); return }
                    ready(port.rawValue)
                case .failed: failure()
                default: break
                }
            }
        }
        listener.start(queue: network)
    }

    func stop() {
        cancelled = true
        listener.newConnectionHandler = nil
        listener.stateUpdateHandler = nil
        listener.cancel()
    }

    deinit { listener.cancel() }
}
#endif
