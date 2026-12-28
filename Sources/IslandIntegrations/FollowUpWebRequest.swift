import Foundation
import IslandCore

/// Safe to display on the Mac. The URL is available only inside the two
/// synchronous user-initiated callbacks, never on the shared session board.
public struct FollowUpWebRequest: Equatable, Sendable {
    public let serverName: String
    public let host: String
    public let opened: Bool
}

struct FollowUpWebDestination {
    let serverName: String
    let host: String
    let url: URL

    init?(_ params: HookJSON) {
        guard params.text("mode") == "url", params["requestedSchema"] == nil,
            !params.text("message").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            (1...512).contains(params.text("elicitationId").utf8.count)
        else { return nil }
        let server = params.text("serverName")
        let raw = params.text("url")
        // Reject ambiguous authorities before Foundation can repair, decode
        // or reinterpret them. A review and a launch must use the same URL.
        guard HookText.matches(server, #"\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z"#),
            raw.utf8.count <= 8192, raw.prefix(8).lowercased() == "https://",
            raw.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 }),
            !HookText.matches(raw, #"(?i)%0[ad]"#),
            let url = URL(string: raw, encodingInvalidCharacters: false), url.absoluteString == raw,
            url.user == nil, url.password == nil, let host = url.host?.lowercased(), host.utf8.count <= 253,
            url.port == nil || url.port == 443
        else { return nil }
        let authority = raw.dropFirst(8).prefix { !"/?#".contains($0) }.lowercased()
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard authority == host || authority == host + ":443", labels.count >= 2,
            let suffix = labels.last, HookText.matches(String(suffix), #"\A[a-z]{2,63}\z"#),
            !["local", "localhost", "internal", "lan", "home", "arpa", "onion"].contains(suffix),
            labels.allSatisfy({
                !$0.hasPrefix("xn--") && HookText.matches(String($0), #"\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z"#)
            })
        else { return nil }
        self.serverName = server
        self.host = host
        self.url = url
    }
}

/// Owned by exactly one verified follow-up run. Only its transport can
/// register or consume entries. Never hold the lock while displaying a modal
/// or launching the browser: the server can resolve a request meanwhile.
final class FollowUpWebRequests: @unchecked Sendable {
    private enum Stage: Equatable {
        case ready, reviewing, opened
        case confirmed(String)
    }
    private struct Entry {
        let destination: FollowUpWebDestination
        let session: String
        let turn: String
        let timestamp: Date
        let deadline: TimeInterval
        var stage = Stage.ready
    }
    private let lock = NSLock()
    private var closed = false
    private var entries = [String: Entry]()

    func register(_ destination: FollowUpWebDestination, for event: IslandEvent, until deadline: TimeInterval) throws {
        guard let id = event.requestID, let turn = event.metadata["turnID"]?.nonempty else {
            throw FollowUpError.protocolError
        }
        try lock.withLock {
            guard !closed else { throw FollowUpError.cancelled }
            entries[id] = Entry(
                destination: destination, session: event.sessionID, turn: turn,
                timestamp: event.timestamp, deadline: deadline)
        }
    }

    private func withEntry<T>(_ event: IslandEvent, _ body: (inout Entry) -> T?) -> T? {
        guard event.agent == "codex", event.phase == .approval, event.tool == "MCP",
            event.metadata["source"] == "followup", event.metadata["followUp"] == "true",
            event.metadata["webElicitation"] == "true", event.metadata["jumpOnly"] == nil,
            event.metadata["remote"] == nil, event.metadata["remoteID"] == nil,
            let id = event.requestID
        else { return nil }
        return lock.withLock {
            guard var entry = entries[id], entry.session == event.sessionID, entry.timestamp == event.timestamp,
                entry.turn == event.metadata["turnID"], ProcessInfo.processInfo.systemUptime < entry.deadline
            else { return nil }
            let result = body(&entry)
            entries[id] = entry
            return result
        }
    }

    func info(for event: IslandEvent) -> FollowUpWebRequest? {
        withEntry(event) { entry in
            FollowUpWebRequest(
                serverName: entry.destination.serverName, host: entry.destination.host,
                opened: entry.stage == .opened)
        }
    }

    func open(for event: IslandEvent, confirm: (URL) -> Bool, open: (URL) -> Bool) -> Bool {
        guard
            let url: URL = withEntry(
                event,
                { entry in
                    guard entry.stage == .ready else { return nil }
                    entry.stage = .reviewing
                    return entry.destination.url
                })
        else { return false }
        let approved = confirm(url)
        guard withEntry(event, { $0.stage == .reviewing }) == true else { return false }
        let launched = approved && open(url)
        return withEntry(
            event,
            { entry in
                guard entry.stage == .reviewing else { return false }
                entry.stage = launched ? .opened : .ready
                return launched
            }) == true
    }

    func confirmation(for event: IslandEvent) -> IslandReply? {
        withEntry(event) { entry in
            guard entry.stage == .opened else { return nil }
            let token = UUID().uuidString
            entry.stage = .confirmed(token)
            return IslandReply(.allow, text: token)
        }
    }

    /// Only the reply minted for this exact request can become an acceptance.
    /// Strip the proof before passing the decision to the wire encoder.
    func consume(_ id: String, reply: IslandReply) -> IslandReply? {
        lock.withLock {
            guard let entry = entries.removeValue(forKey: id), ProcessInfo.processInfo.systemUptime < entry.deadline
            else { return nil }
            if reply.action == .passthrough { return IslandReply(.passthrough) }
            if case .confirmed(let token) = entry.stage, reply == IslandReply(.allow, text: token) {
                return IslandReply(.allow)
            }
            return IslandReply(.deny)
        }
    }

    func remove(_ id: String) { lock.withLock { entries[id] = nil } }
    func close() {
        lock.withLock {
            closed = true
            entries.removeAll()
        }
    }
}
