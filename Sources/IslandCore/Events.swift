import Foundation

public enum IslandPhase: String, Codable, CaseIterable, Sendable {
    case started, working, waiting, approval, question, plan, completed, failed, idle, ended
    public var interactive: Bool { self == .approval || self == .question || self == .plan }
    public var active: Bool { self == .started || self == .working }
    public var finished: Bool { self == .completed || self == .failed || self == .ended }
}

public struct IslandOption: Codable, Equatable, Sendable {
    public var label: String
    public var description: String
    public init(_ label: String, description: String = "") {
        self.label = label
        self.description = description
    }
}

public struct IslandQuestion: Codable, Equatable, Sendable {
    public var id: String
    public var header: String
    public var question: String
    public var options: [IslandOption]
    public var multiSelect: Bool
    public var allowText: Bool
    public init(
        id: String, header: String = "", question: String, options: [IslandOption] = [], multiSelect: Bool = false,
        allowText: Bool = true
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.options = options
        self.multiSelect = multiSelect
        self.allowText = allowText
    }
}

/// Values missing from a source are empty. An event is a patch, not a replacement.
public struct IslandEvent: Equatable, Codable, Sendable {
    public var agent: String
    public var sessionID: String
    public var phase: IslandPhase
    public var timestamp: Date
    public var cwd: String
    public var title: String
    public var prompt: String
    public var message: String
    public var tool: String
    public var command: String
    public var model: String
    public var questions: [IslandQuestion]
    public var metadata: [String: String]
    public var key: String { agent.lowercased() + ":" + sessionID }
    public init(
        agent: String, sessionID: String, phase: IslandPhase, timestamp: Date = Date(), cwd: String = "",
        title: String = "", prompt: String = "", message: String = "", tool: String = "", command: String = "",
        model: String = "", questions: [IslandQuestion] = [], metadata: [String: String] = [:]
    ) {
        self.agent = agent
        self.sessionID = sessionID
        self.phase = phase
        self.timestamp = timestamp
        self.cwd = cwd
        self.title = title
        self.prompt = prompt
        self.message = message
        self.tool = tool
        self.command = command
        self.model = model
        self.questions = questions
        self.metadata = metadata
    }
}

public struct IslandReply: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable {
        case allow, allowSession, deny, answer, feedback, passthrough
    }
    public var action: Action
    public var text: String
    public var answers: [String: [String]]
    public init(_ action: Action, text: String = "", answers: [String: [String]] = [:]) {
        self.action = action
        self.text = text
        self.answers = answers
    }
}
public typealias IslandResponder = @Sendable (IslandReply) -> Void
public typealias IslandSink = @Sendable (IslandEvent, IslandResponder?) -> Void

/// Use the same resolver in helper tools and the app, including isolated smoke runs.
public enum IslandPaths {
    public static var root: URL {
        if let path = ProcessInfo.processInfo.environment["ISLAND_HOME"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #if os(iOS)
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".island", isDirectory: true)
        #else
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".island", isDirectory: true)
        #endif
    }
}
