import Foundation

public struct QuestionDraft: Equatable, Sendable {
    public private(set) var index = 0
    public private(set) var selected: [String: [String]] = [:]
    public var text: [String: String] = [:]
    public var questions: [IslandQuestion]
    public init(questions: [IslandQuestion]) { self.questions = questions }
    public var question: IslandQuestion? { questions.indices.contains(index) ? questions[index] : nil }

    public mutating func choose(_ choice: Int) -> IslandReply? {
        guard let q = question, q.options.indices.contains(choice) else { return nil }
        let label = q.options[choice].label
        if q.multiSelect {
            var choices = selected[q.id] ?? []
            if let n = choices.firstIndex(of: label) { choices.remove(at: n) } else { choices.append(label) }
            selected[q.id] = choices
            return nil
        }
        text[q.id] = nil
        selected[q.id] = [label]
        return advance()
    }
    public func values(for q: IslandQuestion) -> [String] {
        var choices = selected[q.id] ?? []
        if q.allowText, let content = text[q.id]?.trimmingCharacters(in: .whitespacesAndNewlines).nonempty {
            if !q.multiSelect { return [content] }
            if !choices.contains(content) { choices.append(content) }
        }
        return choices
    }
    public var canAdvance: Bool { question.map { !values(for: $0).isEmpty } ?? false }
    public mutating func previous() { index = max(0, index - 1) }
    public mutating func advance() -> IslandReply? {
        guard canAdvance else { return nil }
        if index + 1 < questions.count {
            index += 1
            return nil
        }
        var out: [String: [String]] = [:]
        for (idx, item) in questions.enumerated() {
            let answer = values(for: item)
            if answer.isEmpty {
                index = idx
                return nil
            }
            out[item.id] = answer
        }
        let joined = questions.flatMap { out[$0.id] ?? [] }.joined(separator: ", ")
        return IslandReply(.answer, text: joined, answers: out)
    }
}

/// The queue's identifier, never the currently visible row, authorizes a reply.
/// Hiding a request always hands the decision back to its native client.
@MainActor public final class SessionCoordinator {
    public private(set) var board: SessionBoard
    private var responders: [String: IslandResponder] = [:]
    public init(board: SessionBoard = SessionBoard()) { self.board = board }
    public var awaiting: Int { responders.count }
    public func configure(_ change: (inout SessionBoard) -> Void) {
        change(&board)
        let hidden = board.sessions.values.filter { !$0.pending.isEmpty && board.isFiltered($0) }
        for item in hidden {
            item.pending.compactMap(\.requestID).forEach { close($0, reply: IslandReply(.passthrough)) }
        }
    }
    @discardableResult public func receive(_ raw: IslandEvent, reply: IslandResponder? = nil) -> IslandSession? {
        var e = raw
        guard !e.agent.isEmpty, !e.sessionID.isEmpty else {
            reply?(IslandReply(.passthrough))
            return nil
        }
        if let respond = reply, e.phase.interactive {
            let requestID = e.requestID ?? UUID().uuidString
            guard responders[requestID] == nil else {
                respond(IslandReply(.passthrough))
                return nil
            }
            responders[requestID] = respond
            e.metadata["requestID"] = requestID
        } else {
            e.metadata.removeValue(forKey: "requestID")
            reply?(IslandReply(.passthrough))
        }
        let retired = board.ingest(e, interactive: reply != nil)
        for id in retired { responders.removeValue(forKey: id)?(.init(.passthrough)) }
        guard let session = board.sessions[e.key] else {
            if let id = e.requestID { close(id, reply: .init(.passthrough)) }
            return nil
        }
        if board.isHidden(e.key) {
            for id in session.pending.compactMap(\.requestID) { close(id, reply: .init(.passthrough)) }
            return nil
        }
        if let id = e.requestID, retired.contains(id) { return nil }
        return session
    }
    public func cancel(_ id: String) {
        responders.removeValue(forKey: id)
        board.resolve(id, resumed: false)
    }
    private func close(_ id: String, reply: IslandReply) {
        let cb = responders.removeValue(forKey: id)
        board.resolve(id, resumed: reply.action != .passthrough)
        cb?(reply)
    }
    @discardableResult public func answer(sessionID: String, requestID: String, _ answer: IslandReply) -> Bool {
        guard let event = board.sessions[sessionID]?.pending.first, event.requestID == requestID,
            responders[requestID] != nil
        else { return false }
        switch answer.action {
        case .answer:
            guard event.phase == .question, !event.questions.isEmpty else { return false }
            for q in event.questions {
                guard let vals = answer.answers[q.id], !vals.isEmpty, q.multiSelect || vals.count == 1,
                    vals.allSatisfy({
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count < 65_536
                    }),
                    q.allowText || vals.allSatisfy({ q.options.map(\.label).contains($0) })
                else { return false }
            }
        case .allow, .deny: guard event.phase == .approval || event.phase == .plan else { return false }
        case .feedback:
            guard event.phase == .plan, !answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
        case .allowSession:
            guard event.phase != .question && event.metadata["allowSession"] == "true" else { return false }
        case .passthrough: break
        }
        close(requestID, reply: answer)
        return true
    }
    public func release(where shouldReturn: (IslandEvent) -> Bool) {
        let pending = board.sessions.values.flatMap(\.pending).filter(shouldReturn)
        for event in pending {
            if let token = event.requestID { close(token, reply: .init(.passthrough)) }
        }
    }
    public func reset(_ replacement: SessionBoard = .init()) {
        finish()
        board = replacement
    }
    public func finish() {
        for id in Array(responders.keys) { close(id, reply: .init(.passthrough)) }
    }
}

public struct NotchGeometry: Equatable, Sendable {
    public var isNotched: Bool
    public var screenWidth: Double
    public var cutoutWidth: Double
    public var height: Double
    public var expandedWidth: Double
    public var maximumHeight: Double
    public var compactWidth: Double
    public var topRadius: Double { isNotched ? 6 : 0 }
    public var topInset: Double { isNotched ? 0 : 4 }
    public init(
        screenWidth: Double, screenHeight: Double, physicalWidth: Double, physicalHeight: Double,
        desiredWidth: Double = 640, desiredHeight: Double = 540, customWidth: Double = 0,
        customHeight: Double = 0, compact: Bool = false, showUsage: Bool = false
    ) {
        isNotched = physicalWidth > 0 && physicalHeight > 0
        self.screenWidth = screenWidth
        cutoutWidth = isNotched ? (customWidth > 0 ? customWidth : physicalWidth.rounded()) : 0
        height = customHeight > 0 ? max(18, customHeight) : (isNotched ? physicalHeight + 1 : 24)
        let side = compact ? 39.0 : 104.0
        let capacity = max(200, screenWidth - 28)
        compactWidth = min(capacity, (isNotched ? cutoutWidth : 0) + 2 * side + (showUsage ? (compact ? 198 : 110) : 0))
        expandedWidth = min(capacity, max(desiredWidth, cutoutWidth + 230, compactWidth))
        maximumHeight = min(max(156, desiredHeight), max(156, screenHeight - 52))
    }
}
