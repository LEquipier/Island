import AppKit
import Foundation
import IslandCore
import IslandIntegrations
import SwiftUI

enum HostState: Equatable {
    case new, offline, testing, configuring, removing, connecting
    case online(Date)
    case retry(Int, String)
    case problem(String)
    var description: String {
        switch self {
        case .new: return rt("未配置", "Not set up")
        case .offline: return rt("已断开", "Disconnected")
        case .testing: return rt("正在检测…", "Detecting…")
        case .configuring: return rt("正在配置…", "Setting up…")
        case .removing: return rt("正在移除…", "Removing…")
        case .connecting: return rt("连接中…", "Connecting…")
        case .online: return rt("已连接", "Connected")
        case .retry(let count, _): return rt("正在重连（第 \(count) 次）", "Reconnecting (\(count))")
        case .problem: return rt("需要处理", "Needs attention")
        }
    }
    var busy: Bool {
        switch self {
        case .testing, .configuring, .removing: return true
        default: return false
        }
    }
    var problem: String {
        switch self {
        case .problem(let text), .retry(_, let text): return text
        default: return ""
        }
    }
    var color: Color {
        switch self {
        case .online: return .green
        case .connecting, .testing, .configuring, .removing: return .accentColor
        case .retry, .problem: return .orange
        default: return .secondary
        }
    }
}

@MainActor public final class RemoteCenter: ObservableObject {
    @Published private(set) var hosts = [RemoteHost]()
    @Published private(set) var states = [UUID: HostState]()
    @Published var message = ""
    private var connections = [UUID: SSHStream]()
    private var attempts = [UUID: Int]()
    private var retries = [UUID: DispatchWorkItem]()
    private let root: URL, defaults: UserDefaults, peer: UUID
    let bundle: RemoteBundle
    private(set) var templates: [String: RemoteTemplate]
    private let sink: IslandSink
    private let cancel: @Sendable (String) -> Void
    private let usage: @Sendable (IslandEvent) -> Void
    private var observers = [NSObjectProtocol]()
    private var suspended = false
    private var started = false
    private let sshExecutable: URL
    public var onDisconnect: ((String) -> Void)?
    var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0" }
    public convenience init(
        root: URL = IslandPaths.root, defaults: UserDefaults = .standard, bundleURL: URL? = nil,
        sink: @escaping IslandSink, cancel: @escaping @Sendable (String) -> Void,
        usage: @escaping @Sendable (IslandEvent) -> Void
    ) {
        self.init(root: root, defaults: defaults, bundleURL: bundleURL, sshExecutable: URL(fileURLWithPath: "/usr/bin/ssh"),
                  sink: sink, cancel: cancel, usage: usage)
    }

    init(root: URL, defaults: UserDefaults, bundleURL: URL?, sshExecutable: URL,
         sink: @escaping IslandSink, cancel: @escaping @Sendable (String) -> Void,
         usage: @escaping @Sendable (IslandEvent) -> Void) {
        self.root = root
        self.defaults = defaults
        self.sink = sink
        self.cancel = cancel
        self.usage = usage
        self.sshExecutable = sshExecutable
        self.bundle = RemoteBundle(
            folder: bundleURL ?? (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("Remote"))
        self.templates = bundle.templates
        self.peer = defaults.string(forKey: "remotePeer").flatMap(UUID.init(uuidString:)) ?? UUID()
        if let data = defaults.data(forKey: "remoteHosts"),
            let saved = try? JSONDecoder().decode([RemoteHost].self, from: data)
        {
            self.hosts = saved
        }
    }
    public func start() {
        guard !started else { return }
        started = true
        suspended = false
        for idx in hosts.indices where hosts[idx].manual { hosts[idx].connected = false }
        defaults.set(peer.uuidString, forKey: "remotePeer")
        if !hosts.isEmpty { try? RemoteLogin.persist(hosts, root: root) }
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(
            nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.suspend() }
            })
        observers.append(
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.suspended = false
                    self?.resume()
                }
            })
        resume()
    }
    private func resume() {
        for h in hosts where h.connected && h.configured && !h.manual { connect(h) }
    }
    private func suspend() {
        suspended = true
        for id in Array(connections.keys) {
            stopConnection(id)
            states[id] = .offline
        }
        for idx in hosts.indices where hosts[idx].manual { hosts[idx].connected = false }
        for task in retries.values { task.cancel() }
        retries.removeAll()
    }
    public func stop() {
        started = false
        suspend()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
    }
    func state(_ h: RemoteHost) -> HostState { states[h.id] ?? (h.configured ? .offline : .new) }
    private func persist() {
        do { try RemoteLogin.persist(hosts, root: root) } catch { message = error.localizedDescription }
        if let data = try? JSONEncoder().encode(hosts) { defaults.set(data, forKey: "remoteHosts") }
    }
    func validate(_ host: RemoteHost) throws {
        try host.validate()
        if hosts.contains(where: { $0.id != host.id && $0.fingerprint == host.fingerprint }) {
            throw RemoteIssue(rt("此连接已存在。", "This connection already exists."))
        }
        if let previous = hosts.first(where: { $0.id == host.id }),
            previous.hasRemoteSetup && previous.fingerprint != host.fingerprint
        {
            throw RemoteIssue(rt("修改目标前请先移除原主机的远程设置。", "Remove the previous setup before changing the SSH target."))
        }
    }
    func save(_ host: RemoteHost) throws {
        try validate(host)
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) { hosts[idx] = host } else { hosts.append(host) }
        persist()
    }
    func probe(_ host: RemoteHost) async throws -> RemoteHost {
        try validate(host)
        let data = try await SSHCommand(host, executable: sshExecutable).run(bundle.probeCommand)
        return try bundle.parseProbe(data, host: host)
    }
    private static func verifySetup(_ response: Data, expected: Int) throws {
        struct Reply: Decodable { let configured: Int }
        guard let line = String(decoding: response, as: UTF8.self).split(whereSeparator: \.isNewline).last,
              let reply = try? JSONDecoder().decode(Reply.self, from: Data(line.utf8)),
              reply.configured == expected else {
            throw RemoteIssue(rt("远端配置未能核验。", "Unable to verify the remote setup."))
        }
    }

    func deploy(_ input: RemoteHost, connectAfter: Bool = true) async throws {
        try validate(input)
        guard !state(input).busy else { throw RemoteIssue(rt("此主机正在配置。", "Host setup is already in progress.")) }
        let id = input.id
        states[id] = .configuring
        stopConnection(id)
        do {
            var host = input
            let command = SSHCommand(host, executable: sshExecutable)
            if host.platform.isEmpty { host = try await probe(host) }
            let data = try bundle.configuration(host)
            let path = try bundle.binary(host.platform)
            let blob = try Data(contentsOf: path, options: .mappedIfSafe)
            let uploaded = try await command.run(RemoteBundle.deploy, input: blob, timeout: 90)
            guard String(decoding: uploaded, as: UTF8.self).contains("island.remote/1 ") else {
                throw RemoteIssue(rt("远端助手版本不匹配。", "Incompatible remote helper."))
            }
            host.configured = false
            host.connected = false
            host.setupPending = true
            host.deployed = ""
            try save(host)
            let response = try await command.run(RemoteBundle.configure, input: data)
            try Self.verifySetup(response, expected: host.selected.count)
            host.setupPending = nil
            host.configured = true
            host.deployed = version
            try save(host)
            states[id] = .offline
            if connectAfter { connect(host) }
        } catch {
            states[id] = .problem(error.localizedDescription)
            throw error
        }
    }
    func remove(_ h: RemoteHost, forget: Bool) async {
        guard !state(h).busy else { return }
        disconnect(h)
        var host = h
        host.connected = false
        do {
            if h.hasRemoteSetup {
                states[h.id] = .removing
                let command = SSHCommand(h, executable: sshExecutable)
                let response = try await command.run(RemoteBundle.configure, input: bundle.configuration(h, remove: true))
                try Self.verifySetup(response, expected: 0)
                _ = try await command.run(RemoteBundle.uninstall)
                host.configured = false
                host.setupPending = nil
                host.selected = []
                host.deployed = ""
            }
            if forget {
                hosts.removeAll { $0.id == h.id }
                persist()
            } else {
                try save(host)
            }
            states[h.id] = nil
        } catch { states[h.id] = .problem(error.localizedDescription) }
    }
    func connect(_ input: RemoteHost) {
        guard !suspended, started, input.configured, !state(input).busy else { return }
        let id = input.id
        stopConnection(id)
        if input.autoUpdate && input.deployed != version {
            Task { try? await self.deploy(input) }
            return
        }
        do {
            var host = input
            host.connected = true
            try save(host)
            states[id] = .connecting
            let stream = try SSHStream(
                host: host, root: root, peer: peer, executable: sshExecutable, sink: sink, cancel: cancel, usage: usage
            ) { [weak self] token, connected, info in
                DispatchQueue.main.async { self?.transition(id, token: token, ready: connected, info: info) }
            }
            connections[id] = stream
            try stream.start()
        } catch {
            connections[id] = nil
            states[id] = .problem(error.localizedDescription)
        }
    }
    private func transition(_ id: UUID, token: UUID, ready: Bool, info: String) {
        guard !suspended, started, connections[id]?.id == token else { return }
        if ready {
            states[id] = .online(.now)
            attempts[id] = 0
            return
        }
        connections[id] = nil
        onDisconnect?(id.uuidString)
        guard let host = hosts.first(where: { $0.id == id }), host.connected else {
            states[id] = .offline
            return
        }
        if host.manual {
            if let index = hosts.firstIndex(where: { $0.id == id }) {
                hosts[index].connected = false
                persist()
            }
            states[id] = .problem(info.nonempty ?? rt("隧道已断开。", "Tunnel disconnected."))
            return
        }
        let attempt = (attempts[id] ?? 0) + 1
        attempts[id] = attempt
        states[id] = .retry(attempt, info)
        let item = DispatchWorkItem { [weak self] in
            guard let self, let saved = self.hosts.first(where: { $0.id == id }), saved.connected else { return }
            self.connect(saved)
        }
        retries[id] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + min(120, pow(2, Double(min(7, attempt)))), execute: item)
    }
    private func stopConnection(_ id: UUID) {
        retries.removeValue(forKey: id)?.cancel()
        let channel = connections.removeValue(forKey: id)
        channel?.stop()
        if channel != nil { onDisconnect?(id.uuidString) }
    }
    func disconnect(_ h: RemoteHost) {
        stopConnection(h.id)
        if let idx = hosts.firstIndex(where: { $0.id == h.id }) {
            hosts[idx].connected = false
            persist()
        }
        states[h.id] = h.configured ? .offline : .new
        attempts[h.id] = nil
    }
    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    func manualUpload(_ host: RemoteHost) -> String {
        guard let binary = try? bundle.binary(host.platform),
            let (file, args) = try? host.invocation(RemoteBundle.deploy, ssh: sshExecutable)
        else { return "" }
        return quote(file.path) + " " + args.map(quote).joined(separator: " ") + " < " + quote(binary.path)
    }
}
