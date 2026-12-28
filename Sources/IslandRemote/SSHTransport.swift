import Foundation
import IslandCore
import IslandIntegrations

private let maxFrameSize = 2_200_000

final class SSHCommand: @unchecked Sendable {
    let host: RemoteHost
    let path: URL
    init(_ host: RemoteHost, executable: URL = URL(fileURLWithPath: "/usr/bin/ssh")) {
        self.host = host
        self.path = executable
    }

    func run(_ command: String, input: Data = Data(), timeout: TimeInterval = 35) async throws -> Data {
        let (binary, arguments) = try host.invocation(command, ssh: path)
        return try await Task.detached(priority: .utility) {
            let p = Process()
            let source = Pipe()
            let combined = Pipe()
            p.executableURL = binary
            p.arguments = arguments
            p.standardInput = source
            p.standardOutput = combined
            p.standardError = combined
            try p.run()
            let guardTime = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: guardTime)
            defer { guardTime.cancel() }
            DispatchQueue.global().async {
                if !input.isEmpty { try? PipeWriter.send(input, to: source.fileHandleForWriting, timeout: timeout) }
                try? source.fileHandleForWriting.close()
            }
            var data = Data()
            while let packet = try combined.fileHandleForReading.read(upToCount: 16384), !packet.isEmpty {
                if data.count + packet.count <= 1_048_576 {
                    data.append(packet)
                } else {
                    if p.isRunning { p.terminate() }
                    throw RemoteIssue(rt("SSH 响应过长。", "SSH response was too large."))
                }
            }
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                let diagnostic = String(decoding: data.suffix(512), as: UTF8.self).trimmingCharacters(
                    in: .whitespacesAndNewlines)
                throw RemoteIssue(diagnostic.nonempty ?? rt("SSH 连接失败。", "SSH failed."))
            }
            return data
        }.value
    }
}

struct RemotePacket {
    let kind: String
    let id: String
    let payload: HookPayload?
    let observe: Bool
    var events: [IslandEvent]
    var token: String?
    init(data: Data, host: RemoteHost, root: URL, connection: UUID) throws {
        guard data.count <= maxFrameSize, let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = envelope["Kind"] as? String
        else { throw RemoteIssue("Bad frame") }
        kind = type
        id = envelope["ID"] as? String ?? ""
        observe = host.observeOnly || (envelope["Observe"] as? Bool ?? true)
        events = []
        if type == "ready" {
            payload = nil
            return
        }
        guard !id.isEmpty, id.count <= 20, id.allSatisfy(\.isNumber) else { throw RemoteIssue("Bad request number") }
        if type == "cancel" {
            payload = nil
            return
        }
        guard let source = envelope["Source"] as? String,
            host.selected.contains(source) || source == "trae" && host.selected.contains("trae-cn"),
            let value = envelope["Body"] as? [String: Any]
        else {
            throw RemoteIssue("Unconfigured source")
        }
        let prefix = "remote-\(host.id.uuidString):"
        if type == "usage", host.remoteUsage, ["codex", "claude"].contains(source) {
            let raw = try JSONSerialization.data(withJSONObject: value)
            guard raw.count <= 8192 else { throw RemoteIssue("Invalid usage frame") }
            payload = nil
            events = [
                IslandEvent(
                    agent: source, sessionID: prefix + "usage", phase: .idle,
                    metadata: [
                        "source": "ssh", "remote": host.label, "account": host.label,
                        "usageJSON": String(decoding: raw, as: UTF8.self),
                    ])
            ]
            return
        }
        guard type == "event" else { throw RemoteIssue("Unsupported frame") }
        let parsed = try HookPayload.parse(
            JSONSerialization.data(withJSONObject: value), source: source,
            eventName: (envelope["Event"] as? String)?.nonempty, root: root, environment: [:])
        payload = parsed
        let canReply = !observe && parsed.interactive && parsed.validationErrors.isEmpty
        let key = "ssh:\(connection.uuidString):\(id)"
        let pane = envelope["Pane"] as? String
        let tty = envelope["TTY"] as? String
        let terminal = RemoteLogin.attributes(mark: envelope["Terminal"] as? String, host: host, root: root)
        let allowed: Set<String> = [
            "model", "project", "effort", "branch", "parentID", "plan", "files", "diff", "tasks",
            "displayName", "goal", "goalStatus", "tool", "allowSession", "contextPercent",
            "outputSpeed", "fallback_title", "permissions", "hookEvent", "jumpOnly", "role",
        ]
        events = parsed.events.enumerated().map { index, raw in
            var e = raw
            e.sessionID = prefix + raw.sessionID
            var meta = raw.metadata.filter { allowed.contains($0.key) }
            if let parent = raw.metadata["parentID"] { meta["parentID"] = prefix + parent }
            meta["source"] = "ssh"
            meta["sshHost"] = host.address
            meta["remote"] = host.label
            meta["remoteID"] = host.id.uuidString
            meta["remoteSessionID"] = raw.sessionID
            if let pane, pane.range(of: #"^%[0-9]{1,10}$"#, options: .regularExpression) != nil {
                meta["remotePane"] = pane
            }
            if let tty, tty.range(of: #"^/dev/(?:pts/|tty)[A-Za-z0-9]{1,24}$"#, options: .regularExpression) != nil {
                meta["remoteTTY"] = tty
            }
            if canReply && index == 0 {
                meta["requestID"] = key
            } else if e.phase.interactive {
                meta["jumpOnly"] = "true"
            }
            e.metadata = meta.merging(terminal) { _, local in local }
            return e
        }
        if canReply && !events.isEmpty { token = key }
    }
}

/// A connection is a child of the app. Closing its stdin tears down the user
/// socket on the host. Each connection has a new, non-reusable ID.
final class SSHStream: @unchecked Sendable {
    let id = UUID()
    private let host: RemoteHost
    private let root: URL
    private let queue = DispatchQueue(label: "local.island.remote.connection", qos: .userInitiated)
    private let writer = DispatchQueue(label: "local.island.remote.output", qos: .userInitiated)
    private let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
    private var pending = [String: String]()
    private var buffer = Data(), diagnostic = Data()
    private var closed = false, ready = false
    private let sink: IslandSink
    private let cancel: @Sendable (String) -> Void
    private let usage: @Sendable (IslandEvent) -> Void
    private let status: @Sendable (UUID, Bool, String) -> Void
    init(
        host: RemoteHost, root: URL, peer: UUID, executable: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        sink: @escaping IslandSink, cancel: @escaping @Sendable (String) -> Void,
        usage: @escaping @Sendable (IslandEvent) -> Void, status: @escaping @Sendable (UUID, Bool, String) -> Void
    ) throws {
        self.host = host
        self.root = root
        self.sink = sink
        self.cancel = cancel
        self.usage = usage
        self.status = status
        let launch = try host.invocation(RemoteBundle.serve(peerID: peer, usage: host.remoteUsage), ssh: executable)
        process.executableURL = launch.0
        process.arguments = launch.1
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
    }
    func start() throws {
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            self.queue.async { [weak self] in
                self?.end(reason: process.terminationStatus == 0 ? "" : "SSH \(process.terminationStatus)")
            }
        }
        try process.run()
        let out = output.fileHandleForReading
        out.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.queue.async { [weak self] in self?.receive(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.queue.async { [weak self] in self?.diagnostic = Data(data.suffix(512)) }
        }
        queue.asyncAfter(deadline: .now() + 18) { [weak self] in
            guard let self, !self.closed, !self.ready else { return }
            self.end(reason: rt("等待连接超时。", "Timed out waiting for the remote."))
        }
    }
    func stop() {
        queue.sync { end(reason: "") }
    }
    private func end(reason: String) {
        guard !closed else { return }
        closed = true
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        writer.async { [input] in try? input.fileHandleForWriting.close() }
        if process.isRunning { process.terminate() }
        for token in pending.values { cancel(token) }
        pending.removeAll()
        let last = String(decoding: diagnostic, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        status(id, false, last.nonempty ?? reason)
    }
    private func send(_ kind: String, _ requestID: String, _ value: String = "") {
        guard !closed else { return }
        do {
            var data = try JSONSerialization.data(withJSONObject: ["Kind": kind, "ID": requestID, "Result": value])
            data.append(10)
            let frame = data
            writer.async { [weak self] in
                guard let self else { return }
                do { try PipeWriter.send(frame, to: self.input.fileHandleForWriting, timeout: 3) } catch {
                    self.queue.async { [weak self] in self?.end(reason: rt("隧道已断开。", "Connection lost.")) }
                }
            }
        } catch { end(reason: rt("隧道已断开。", "Connection lost.")) }
    }
    private func receive(_ chunk: Data) {
        guard !closed else { return }
        buffer.append(chunk)
        while let i = buffer.firstIndex(of: 10) {
            let data = Data(buffer[..<i])
            buffer.removeSubrange(...i)
            guard let packet = try? RemotePacket(data: data, host: host, root: root, connection: id) else { continue }
            switch packet.kind {
            case "ready":
                if !ready {
                    ready = true
                    status(id, true, "")
                }
            case "cancel":
                if let token = pending.removeValue(forKey: packet.id) { cancel(token) }
            case "usage":
                if ready, let event = packet.events.first { usage(event) }
            case "event":
                guard ready, let payload = packet.payload, pending[packet.id] == nil else { continue }
                if let token = packet.token, pending.count < 128 {
                    pending[packet.id] = token
                    send("pending", packet.id)
                    for (index, event) in packet.events.enumerated() {
                        if index == 0 {
                            sink(event) { [weak self] reply in
                                self?.queue.async { [weak self] in
                                    guard let self, self.pending.removeValue(forKey: packet.id) == token else { return }
                                    self.send("reply", packet.id, payload.output(for: reply))
                                }
                            }
                        } else {
                            sink(event, nil)
                        }
                    }
                } else {
                    for event in packet.events { sink(event, nil) }
                    send("reply", packet.id, payload.defaultOutput)
                }
            default: continue
            }
        }
        if buffer.count > maxFrameSize { end(reason: "Frame exceeds the limit") }
    }
}
