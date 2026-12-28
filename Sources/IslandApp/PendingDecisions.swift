import Foundation
import IslandCore

/// Owns requests only while a focus check is in flight. Closing a session or
/// cancelling its socket invalidates its tickets before any delayed check returns.
@MainActor final class PendingDecisions {
    private struct Ticket {
        let event: IslandEvent
        let reply: IslandResponder?
    }
    private var tickets = [UUID: Ticket]()
    var count: Int { tickets.count }
    func begin(_ event: IslandEvent, reply: IslandResponder?) -> UUID {
        let key = UUID()
        tickets[key] = Ticket(event: event, reply: reply)
        return key
    }
    func claim(_ key: UUID) -> Bool { tickets.removeValue(forKey: key) != nil }
    func cancel(_ requestID: String) {
        tickets = tickets.filter { $0.value.event.requestID != requestID }
    }
    func invalidate(for event: IslandEvent) {
        let tokens = tickets.compactMap { key, item -> UUID? in
            let old = item.event
            guard old.key == event.key else { return nil }
            if let token = event.metadata["resolvedRequestID"], old.requestID == token { return key }
            if event.phase.finished && event.timestamp >= old.timestamp { return key }
            if item.reply == nil && event.timestamp > old.timestamp { return key }
            return nil
        }
        for id in tokens { tickets.removeValue(forKey: id)?.reply?(.init(.passthrough)) }
    }
    func stop() {
        let all = tickets
        tickets.removeAll()
        for event in all.values { event.reply?(.init(.passthrough)) }
    }
}
