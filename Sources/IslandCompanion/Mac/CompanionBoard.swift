#if os(macOS)
import Foundation
import IslandCore

struct PhoneAccess: Codable, Equatable, Sendable {
    var details = false
    var replies = false
    var followUps = false
    var files = false

    mutating func normalize() {
        if !details {
            replies = false
            followUps = false
            files = false
        }
    }
}

enum AcceptedAction: Equatable {
    case reply(IslandEvent, String, IslandReply)
    case followUp(IslandEvent, String)
    case preview(DocumentPermit)
}

/// The phone never sees local request IDs, callbacks, absolute paths or PIDs. Each
/// per-device permit references one precise version of a currently visible session.
struct CompanionBoard {
    private struct Grant {
        let sessionID: UUID
        let token: UUID
        let event: IslandEvent
        let expires: Date
        let access: PhoneAccess
        let canReply: Bool
        let canFollowUp: Bool
        let documents: [DocumentPermit]
        var used = false
    }

    private var identities: [String: UUID] = [:]
    private var grants: [UUID: Grant] = [:]
    private var recentActions: [UUID] = []

    mutating func invalidate() { grants.removeAll() }

    mutating func invalidateAction(for event: IslandEvent) {
        guard let id = identities[event.key], grants[id]?.event == event else { return }
        grants[id]?.used = true
    }

    mutating func snapshot(_ sessions: [IslandSession], name: String, access: PhoneAccess, projects: [SharedProject],
                           allowFollowUp: (IslandEvent) -> Bool, replyHandler: Bool, now: Date = .now) -> PhoneSnapshot {
        var items: [PhoneSession] = []
        var current: [UUID: Grant] = [:]
        var size = 0
        var live = Set<String>()
        for session in sessions where session.phase != .ended {
            let event = session.current
            guard live.insert(event.key).inserted, items.count < 80,
                  size < PeerFrame.downLimit - 64 * 1024 else { continue }
            let id = identities[event.key] ?? UUID()
            identities[event.key] = id
            let agent = event.agent.utf8.count <= 48 && event.agent.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) }) ? event.agent : "agent"
            let name = PhonePrivacy.safe(event.agentName, limit: 64)
            var item = PhoneSession(id: id, agent: agent, agentName: name,
                                    project: PhonePrivacy.safe(event.projectName, limit: 90),
                                    title: access.details ? PhonePrivacy.safe(session.title, limit: 180) : name,
                                    phase: event.phase, updated: session.lastActivity, pinned: session.pinned, unread: session.unread)
            item.remote = event.metadata["remote"] != nil || event.metadata["source"] == "ssh"
            if access.details {
                item.model = PhonePrivacy.safe(event.model, limit: 80)
                item.tool = PhonePrivacy.safe(event.tool, limit: 100)
                if let percentage = Int(event.metadata["contextPercent"] ?? "") { item.contextPercent = min(100, max(0, percentage)) }
                item.prompt = PhonePrivacy.safe(event.prompt, limit: 2400)
                item.message = PhonePrivacy.safe(event.message, limit: 5400)
                item.command = PhonePrivacy.safe(event.command, limit: 3800)
                item.plan = PhonePrivacy.safe(event.metadata["plan"] ?? "", limit: 12_000)
                item.diff = PhonePrivacy.safe(event.metadata["diff"] ?? "", limit: 12_000)
                if let raw = event.metadata["tasks"], raw.utf8.count < 24 * 1024,
                   let tasks = try? JSONDecoder().decode([PhoneTask].self, from: Data(raw.utf8)) {
                    item.tasks = tasks.prefix(32).map { task in
                        PhoneTask(title: PhonePrivacy.safe(task.title, limit: 180), status: PhonePrivacy.safe(task.status, limit: 32))
                    }
                }
                item.history = session.history.suffix(4).compactMap { history in
                    guard history.timestamp != event.timestamp || history.message != event.message else { return nil }
                    return PhoneTurn(at: history.timestamp, prompt: PhonePrivacy.safe(history.prompt, limit: 600), message: PhonePrivacy.safe(history.message, limit: 1400))
                }
                item.questions = Self.visibleQuestions(event.questions)
                let validReply = access.replies && replyHandler && !item.remote && Self.canReply(session, visible: item)
                let validFollowUp = access.followUps && !item.remote && ["codex","claude"].contains(event.agent)
                    && [.completed, .idle].contains(event.phase) && event.parentKey == nil && session.pending.isEmpty && allowFollowUp(event)
                let last = grants[id]
                let docs = access.files ? CompanionFiles.permits(event: event, projects: projects, prior: last?.documents ?? []) : []
                item.documents = docs.map(\.document)
                let same = last?.event == event && last?.access == access && last?.documents == docs &&
                    last?.canReply == validReply && last?.canFollowUp == validFollowUp
                let grant: Grant
                if let last, same && last.expires.timeIntervalSince(now) > 60 { grant = last }
                else {
                    grant = Grant(sessionID: id, token: UUID(), event: event, expires: now.addingTimeInterval(120), access: access,
                                  canReply: validReply, canFollowUp: validFollowUp, documents: docs, used: same && last?.used == true)
                }
                item.canReply = validReply && !grant.used
                item.canFollowUp = validFollowUp && !grant.used
                if !docs.isEmpty || item.canReply || item.canFollowUp {
                    item.permit = grant.token
                    item.deadline = grant.expires
                }
                current[id] = grant
            }
            let estimated = (try? JSONEncoder().encode(item).count) ?? PeerFrame.downLimit
            if size + estimated >= PeerFrame.downLimit - 64 * 1024 {
                current[id] = nil
                size = PeerFrame.downLimit
                continue
            }
            size += estimated
            items.append(item)
        }
        grants = current
        identities = identities.filter { live.contains($0.key) }
        return PhoneSnapshot(deviceName: name, detailsEnabled: access.details,
                             filesEnabled: access.details && access.files && !projects.isEmpty,
                             sessions: items, totalCount: live.count)
    }

    private static func visibleQuestions(_ raw: [IslandQuestion]) -> [IslandQuestion] {
        guard raw.count <= 12 else { return [] }
        var names = Set<String>()
        return raw.compactMap { item in
            guard item.options.count <= 24, !item.id.isEmpty, names.insert(item.id).inserted,
                  item.id.utf8.count <= 120, !PhonePrivacy.sensitive(item.id) else { return nil }
            var copy = item
            copy.header = PhonePrivacy.safe(item.header, limit: 160)
            copy.question = PhonePrivacy.safe(item.question, limit: 1200)
            copy.options = item.options.map { .init(PhonePrivacy.safe($0.label, limit: 220),
                                                    description: PhonePrivacy.safe($0.description, limit: 560)) }
            return copy
        }
    }

    private static func canReply(_ session: IslandSession, visible item: PhoneSession) -> Bool {
        let event = session.current
        guard event.phase.interactive, let request = event.requestID, session.pending.first?.requestID == request,
              event.metadata["webElicitation"] != "true", event.metadata["source"] == "hook", event.metadata["jumpOnly"] != "true", event.metadata["readOnly"] != "true" else { return false }
        switch event.phase {
        case .question:
            return !item.questions.isEmpty && item.questions == event.questions &&
                item.questions.allSatisfy { $0.allowText || !$0.options.isEmpty }
        case .approval, .plan:
            let fields = [event.tool, event.command, event.message, event.metadata["diff"] ?? "", event.metadata["plan"] ?? ""]
            guard !fields.contains(where: { $0.contains("••••") || $0.contains("[redacted]") || $0.hasSuffix("…") }),
                  fields == [item.tool, item.command, item.message, item.diff, item.plan] else { return false }
            if event.phase == .plan { return !item.plan.isEmpty }
            return !item.command.isEmpty || !item.diff.isEmpty
        default: return false
        }
    }

    mutating func accept(_ action: PhoneAction, sessions: [IslandSession], access: PhoneAccess, projects: [SharedProject],
                         now: Date = .now) throws -> AcceptedAction {
        guard !recentActions.contains(action.id), access.details, let grant = grants[action.session],
              grant.token == action.permit, grant.expires > now, grant.access == access,
              let current = sessions.first(where: { $0.id == grant.event.key }), current.current == grant.event
        else { throw CompanionFailure.changed }
        recentActions.append(action.id)
        if recentActions.count > 256 { recentActions.removeFirst(recentActions.count - 256) }
        if action.kind == .preview {
            guard access.files, action.reply == nil, action.text.isEmpty, let id = action.document,
                  let doc = grant.documents.first(where: { $0.document.id == id }), projects.contains(doc.project)
            else { throw CompanionFailure.fileUnavailable }
            return .preview(doc)
        }
        guard !grant.used, action.document == nil else { throw CompanionFailure.changed }
        let result: AcceptedAction
        switch action.kind {
        case .reply:
            guard access.replies, grant.canReply, let request = grant.event.requestID,
                  current.pending.first?.requestID == request, let reply = action.reply, action.text.isEmpty,
                  Self.validate(reply, event: grant.event) else { throw CompanionFailure.denied }
            result = .reply(grant.event, request, reply)
        case .followUp:
            guard grant.canFollowUp, access.followUps, action.reply == nil, Self.safeInput(action.text) else { throw CompanionFailure.denied }
            result = .followUp(grant.event, action.text)
        case .preview: throw CompanionFailure.denied
        }
        grants[action.session]?.used = true
        return result
    }

    func validPreview(_ action: PhoneAction, sessions: [IslandSession], permit: DocumentPermit) -> Bool {
        guard let grant = grants[action.session], grant.token == action.permit, grant.expires > .now,
              grant.documents.contains(permit), grant.access.details && grant.access.files else { return false }
        return sessions.contains { $0.current == grant.event }
    }

    private static func safeInput(_ value: String) -> Bool {
        value.utf8.count <= 8192 && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            value.unicodeScalars.allSatisfy { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }
    }

    static func validate(_ reply: IslandReply, event: IslandEvent) -> Bool {
        switch reply.action {
        case .allow, .deny:
            return [.plan, .approval].contains(event.phase) && reply.answers.isEmpty && reply.text.isEmpty
        case .feedback:
            return event.phase == .plan && reply.answers.isEmpty && safeInput(reply.text)
        case .answer:
            guard event.phase == .question, reply.answers.count == event.questions.count, !event.questions.isEmpty else { return false }
            var labels = [String]()
            for question in event.questions {
                guard let values = reply.answers[question.id], !values.isEmpty, values.count <= 25,
                      Set(values).count == values.count, question.multiSelect || values.count == 1,
                      values.allSatisfy(safeInput) else { return false }
                let other = values.filter { !question.options.map(\.label).contains($0) }
                if !other.isEmpty && (!question.allowText || other.count != 1) { return false }
                labels.append(contentsOf: values)
            }
            return reply.text == labels.joined(separator: ", ") && reply.text.utf8.count <= 16_384
        case .allowSession, .passthrough: return false
        }
    }
}
#endif
