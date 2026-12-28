import Darwin
import Foundation
import IslandCore

/// Each client owns exactly one frame and (optionally) a single answer.
/// There is no globally addressable approve command or network listener.
private struct BridgeFrame: Codable {
    let events: [IslandEvent]
    let interactive: Bool
    let timeout: Int

    static let maxTimeout = 86400
    static let maxResponse = 1 << 18
}

private enum UnixEndpoint {
    static func make() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IntegrationError.io("socket", errno) }
        guard configure(fd) else {
            let code = errno
            close(fd)
            throw IntegrationError.io("socket", code)
        }
        return fd
    }

    static func configure(_ fd: Int32) -> Bool {
        var yes: Int32 = 1
        return fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 &&
            fcntl(fd, F_SETFL, O_NONBLOCK) != -1 &&
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0
    }

    static func isLocalUser(_ fd: Int32) -> Bool {
        var uid: uid_t = .max, gid: gid_t = .max
        return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
    }

    static func address(_ path: String, _ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path), !path.contains("\0")
        else { throw IntegrationError.invalid("socket path") }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            bytes.withUnsafeBytes { buffer.copyBytes(from: $0) }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                call($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func verifySocket(_ path: String) throws -> stat {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw IntegrationError.unavailable }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw IntegrationError.unsafePath(path) }
        return info
    }
}

/// Serial, non-blocking server for the macOS app. The sink may dispatch to
/// MainActor. Responses may arrive on any queue. Stale requests are cancelled
/// on disconnect, timeout, bridge stop or app shutdown.
public final class IslandBridge: @unchecked Sendable {
    private final class Peer {
        let fd: Int32
        let reader: DispatchSourceRead
        let timer: DispatchSourceTimer
        var writer: DispatchSourceWrite?
        var input = Data()
        var response = Data()
        var requestID: String?
        var received = false

        init(fd: Int32, queue: DispatchQueue) {
            self.fd = fd
            self.reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            self.timer = DispatchSource.makeTimerSource(queue: queue)
        }
    }

    public let socketURL: URL
    private let paths: IntegrationPaths
    private let queue = DispatchQueue(label: "app.island.hooks.socket", qos: .userInitiated)
    private let queueTag = DispatchSpecificKey<Int>()
    private var listener: DispatchSourceRead?
    private var lockFD: Int32 = -1
    private var inode: ino_t = 0
    private var peers: [Int32: Peer] = [:]
    private var sink: IslandSink?
    private var cancel: (@Sendable (String) -> Void)?

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, root: URL? = nil) {
        paths = IntegrationPaths(home: home, root: root)
        socketURL = paths.socket
        queue.setSpecific(key: queueTag, value: 1)
    }

    deinit { stop() }

    private func sync<T>(_ block: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueTag) != nil { return try block() }
        return try queue.sync(execute: block)
    }

    public func start(onEvent: @escaping IslandSink, onCancel: @escaping @Sendable (String) -> Void = { _ in }) throws {
        try sync {
            guard listener == nil else { throw IntegrationError.busy }
            try IntegrationFiles.ownedDirectory(paths.root)
            let run = socketURL.deletingLastPathComponent()
            try IntegrationFiles.ownedDirectory(run, requirePrivate: true)
            let newLock = try IntegrationFiles.lock(run.appendingPathComponent("bridge.lock"))
            var fd: Int32 = -1
            var bound = false
            let path = socketURL.path
            do {
                var info = stat()
                if lstat(path, &info) == 0 {
                    // Only a previous server's socket, never a regular file.
                    _ = try UnixEndpoint.verifySocket(path)
                    guard unlink(path) == 0 else { throw IntegrationError.io(path, errno) }
                }
                fd = try UnixEndpoint.make()
                guard try UnixEndpoint.address(path, { Darwin.bind(fd, $0, $1) }) == 0 else {
                    throw IntegrationError.io(path, errno)
                }
                bound = true
                guard chmod(path, 0o600) == 0, listen(fd, 64) == 0 else { throw IntegrationError.io(path, errno) }
                inode = try UnixEndpoint.verifySocket(path).st_ino
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self, fd] in self?.acceptClients(fd) }
                source.setCancelHandler { [fd] in close(fd) }
                listener = source
                lockFD = newLock
                sink = onEvent
                cancel = onCancel
                source.activate()
            } catch {
                if fd >= 0 { close(fd) }
                if bound { unlink(path) }
                close(newLock)
                throw error
            }
        }
    }

    public func stop() {
        sync {
            guard let source = listener else { return }
            listener = nil
            source.cancel()
            for peer in Array(peers.values) { disconnect(peer) }
            if let info = try? UnixEndpoint.verifySocket(socketURL.path), info.st_ino == inode {
                unlink(socketURL.path)
            }
            if lockFD >= 0 { close(lockFD) }
            lockFD = -1
            cancel = nil
            sink = nil
        }
    }

    private func acceptClients(_ socketFD: Int32) {
        guard listener != nil else { return }
        // Avoid monopolising the queue when several agents start together.
        for _ in 0..<32 {
            let fd = accept(socketFD, nil, nil)
            guard fd >= 0 else { return }
            guard peers.count < 128, UnixEndpoint.configure(fd), UnixEndpoint.isLocalUser(fd) else {
                close(fd)
                continue
            }
            let peer = Peer(fd: fd, queue: queue)
            peers[fd] = peer
            peer.reader.setEventHandler { [weak self, weak peer] in
                if let peer { self?.read(peer) }
            }
            peer.reader.setCancelHandler { close(fd) }
            peer.timer.setEventHandler { [weak self, weak peer] in
                if let peer { self?.disconnect(peer) }
            }
            peer.timer.schedule(deadline: .now() + .seconds(3))
            peer.timer.activate()
            peer.reader.activate()
        }
    }

    private func disconnect(_ peer: Peer) {
        guard peers[peer.fd] === peer else { return }
        peers.removeValue(forKey: peer.fd)
        peer.timer.cancel()
        peer.writer?.cancel()
        peer.reader.cancel()
        if let id = peer.requestID { cancel?(id) }
    }

    private func read(_ peer: Peer) {
        guard peers[peer.fd] === peer else { return }
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let count = recv(peer.fd, &buffer, buffer.count, 0)
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
            }
            guard count > 0, !peer.received, peer.input.count + count <= IntegrationFiles.limit + 1
            else { disconnect(peer); return }
            peer.input.append(buffer, count: count)
            if let newline = buffer[..<count].firstIndex(of: 10) {
                guard newline == count - 1 else { disconnect(peer); return }
                peer.received = true
                process(peer)
                return
            }
        }
    }

    private func process(_ peer: Peer) {
        guard let frame = try? JSONDecoder().decode(BridgeFrame.self, from: peer.input),
              (1...2).contains(frame.events.count), let event = frame.events.first,
              !frame.interactive || (frame.events.count == 1 && event.phase.interactive),
              frame.events.allSatisfy({ !$0.agent.isEmpty && !$0.sessionID.isEmpty && $0.key == event.key }),
              let sink else { disconnect(peer); return }
        peer.input.removeAll(keepingCapacity: false)
        // Only a verified in-process follow-up may create a web prompt.
        // Reject the entire forged frame, including any attached URL or text.
        if frame.events.contains(where: { $0.metadata["webElicitation"] != nil }) {
            enqueue(IslandReply(.passthrough), on: peer)
            return
        }
        if !frame.interactive {
            for var item in frame.events {
                item.metadata.removeValue(forKey: "requestID")
                sink(item, nil)
            }
            enqueue(IslandReply(.passthrough), on: peer)
            return
        }

        var pending = event
        let id = UUID().uuidString
        pending.metadata["requestID"] = id
        peer.requestID = id
        peer.timer.schedule(deadline: .now() + .seconds(min(BridgeFrame.maxTimeout, max(1, frame.timeout))))
        let fd = peer.fd
        sink(pending, { [weak self] reply in
            self?.queue.async { [weak self] in
                guard let self, let current = self.peers[fd], current.requestID == id else { return }
                current.requestID = nil
                self.enqueue(reply, on: current)
            }
        })
    }

    private func enqueue(_ reply: IslandReply, on peer: Peer) {
        guard peers[peer.fd] === peer else { return }
        guard let bytes = try? JSONEncoder().encode(reply), bytes.count <= BridgeFrame.maxResponse
        else { disconnect(peer); return }
        peer.response = bytes
        peer.response.append(10)
        peer.timer.schedule(deadline: .now() + .seconds(3))
        flush(peer)
    }

    private func flush(_ peer: Peer) {
        guard peers[peer.fd] === peer else { return }
        while !peer.response.isEmpty {
            let n = peer.response.withUnsafeBytes { send(peer.fd, $0.baseAddress, $0.count, 0) }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if peer.writer == nil {
                    let writer = DispatchSource.makeWriteSource(fileDescriptor: peer.fd, queue: queue)
                    writer.setEventHandler { [weak self, weak peer] in if let peer { self?.flush(peer) } }
                    peer.writer = writer
                    writer.activate()
                }
                return
            }
            guard n > 0 else { break }
            peer.response.removeFirst(n)
        }
        disconnect(peer)
    }
}

/// Blocking command-line side. All socket operations are bounded. Failure to
/// contact the app is reported to the caller, which leaves native prompts alone.
public struct IslandBridgeClient: Sendable {
    public let socketURL: URL
    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, root: URL? = nil) {
        socketURL = IntegrationPaths(home: home, root: root).socket
    }

    public func exchange(_ events: [IslandEvent], interactive: Bool = false, timeout: Int = 7100) throws -> IslandReply {
        let path = socketURL.path
        try IntegrationFiles.ownedDirectory(socketURL.deletingLastPathComponent(), create: false, requirePrivate: true)
        _ = try UnixEndpoint.verifySocket(path)
        let fd = try UnixEndpoint.make()
        defer { close(fd) }
        let connectBy = ProcessInfo.processInfo.systemUptime + 1.5
        if try UnixEndpoint.address(path, { connect(fd, $0, $1) }) != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN else { throw IntegrationError.unavailable }
            try wait(fd, events: Int16(POLLOUT), deadline: connectBy)
            var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0
            else { throw IntegrationError.unavailable }
        }
        guard UnixEndpoint.isLocalUser(fd) else { throw IntegrationError.unavailable }
        let seconds = min(max(1, timeout), BridgeFrame.maxTimeout)
        var bytes = try JSONEncoder().encode(BridgeFrame(events: events, interactive: interactive, timeout: seconds))
        guard bytes.count <= IntegrationFiles.limit else { throw IntegrationError.tooLarge }
        bytes.append(10)
        while !bytes.isEmpty {
            try wait(fd, events: Int16(POLLOUT), deadline: connectBy)
            let n = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            if n == -1 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { throw IntegrationError.unavailable }
            bytes.removeFirst(n)
        }
        let deadline = interactive ? ProcessInfo.processInfo.systemUptime + Double(seconds) : connectBy
        var buffer = [UInt8](repeating: 0, count: 8192)
        var data = Data()
        while data.count <= BridgeFrame.maxResponse {
            try wait(fd, events: Int16(POLLIN), deadline: deadline)
            let count = recv(fd, &buffer, buffer.count, 0)
            if count == -1 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { throw IntegrationError.unavailable }
            data.append(buffer, count: count)
            if data.last == 10 {
                guard data.count <= BridgeFrame.maxResponse + 1 else { throw IntegrationError.tooLarge }
                return try JSONDecoder().decode(IslandReply.self, from: data)
            }
        }
        throw IntegrationError.tooLarge
    }

    private func wait(_ fd: Int32, events: Int16, deadline: TimeInterval) throws {
        var item = pollfd(fd: fd, events: events, revents: 0)
        repeat {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw IntegrationError.timedOut }
            let n = poll(&item, 1, Int32(ceil(remaining * 1000)))
            if n < 0 && errno == EINTR { continue }
            guard n != 0 else { throw IntegrationError.timedOut }
            guard n > 0, item.revents & events != 0 else { throw IntegrationError.unavailable }
            return
        } while true
    }
}
