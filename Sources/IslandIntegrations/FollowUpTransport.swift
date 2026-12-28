import Darwin
import Foundation
import IslandCore

/// The client process receives its prompt and all replies through JSON lines.
/// No user-supplied text, path or session-derived executable is run by a shell.
final class FollowUpTransport {
    let task = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()

    init(identity: FollowUpIdentity) throws {
        let session = identity.session
        let tmp = identity.paths.root.appendingPathComponent("tmp")
        try IntegrationFiles.ownedDirectory(tmp,requirePrivate:true)
        var env = LocalProgram.environment(identity.paths)
        env["ISLAND_HOME"] = identity.paths.root.path
        env["ISLAND_FOLLOWUP"] = session.key
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        if session.agent == "codex" {
            env["CODEX_HOME"] = identity.configRoot.path
            task.arguments = ["app-server","--listen","stdio://","-c","check_for_update_on_startup=false"]
        } else {
            env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            task.arguments = [
                "--resume",session.sessionID, "--print","--input-format","stream-json","--output-format","stream-json",
                "--verbose", "--permission-mode","plan","--permission-prompt-tool","stdio", "--strict-mcp-config",
                "--disable-slash-commands", "--tools","Read,Grep,Glob,AskUserQuestion"
            ]
        }
        task.executableURL = identity.cli
        task.currentDirectoryURL = identity.directory
        task.environment = env
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting.fileDescriptor
        guard fcntl(writer,F_SETNOSIGPIPE,1) != -1, fcntl(writer,F_SETFL,O_NONBLOCK) != -1 else { throw FollowUpError.unavailable }
        try identity.recheck()
        try task.run()
    }

    deinit { finish() }
    func finish() {
        try? input.fileHandleForWriting.close()
        if task.isRunning { task.terminate() }
    }

    func send(_ object: HookJSON) throws {
        var data = try IntegrationFiles.json(object)
        guard data.count <= IntegrationFiles.limit else { throw FollowUpError.protocolError }
        data.append(10)
        let until = ProcessInfo.processInfo.systemUptime + 2
        let fd = input.fileHandleForWriting.fileDescriptor
        while !data.isEmpty {
            guard ProcessInfo.processInfo.systemUptime < until else { throw FollowUpError.timedOut }
            var status = pollfd(fd:fd,events:Int16(POLLOUT),revents:0)
            let result = poll(&status,1,150)
            if result == 0 || result < 0 && errno == EINTR { continue }
            guard result > 0 && status.revents & Int16(POLLOUT) != 0 else { throw FollowUpError.interrupted }
            let length = data.withUnsafeBytes { Darwin.write(fd,$0.baseAddress,min(16384,$0.count)) }
            if length < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard length > 0 else { throw FollowUpError.interrupted }
            data.removeFirst(length)
        }
    }

    func next() throws -> HookJSON? {
        if let frame = try readFrame() { return frame }
        let fd = output.fileHandleForReading.fileDescriptor
        var status = pollfd(fd:fd,events:Int16(POLLIN),revents:0)
        let result = poll(&status,1,100)
        if result == 0 || result < 0 && errno == EINTR { return nil }
        guard result > 0, status.revents & Int16(POLLIN) != 0 else { throw FollowUpError.interrupted }
        var data = [UInt8](repeating:0,count:32768)
        let n = read(fd,&data,data.count)
        guard n > 0 else { throw FollowUpError.interrupted }
        guard n + buffer.count <= 8 << 20 else { throw FollowUpError.protocolError }
        buffer.append(data,count:n)
        return try readFrame()
    }

    private func readFrame() throws -> HookJSON? {
        guard let newline = buffer.firstIndex(of:10) else { return nil }
        let line = buffer[..<newline]
        buffer.removeSubrange(...newline)
        guard let value = try? JSONSerialization.jsonObject(with:line) as? HookJSON else { throw FollowUpError.protocolError }
        return value
    }
}

private final class ReplySlot: @unchecked Sendable {
    private let lock = NSLock()
    private var result: IslandReply?
    func set(_ value: IslandReply) {
        lock.lock()
        defer { lock.unlock() }
        if result == nil { result = value }
    }
    var value: IslandReply? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

private struct FollowUpRequest {
    let localID: String
    let deadline: Double
    let slot: ReplySlot
    let response: (IslandReply) -> HookJSON
}

final class FollowUpRun: @unchecked Sendable {
    let session: IslandEvent
    let deadline: Double
    let onEvent: IslandSink
    let onCancel: @Sendable (String) -> Void
    let webRequests = FollowUpWebRequests()
    private let lock = NSLock()
    private var cancelled = false
    private var submitted = false
    private var pending = [String:FollowUpRequest]()
    var turnID = ""
    var finalText = ""

    init(session: IslandEvent, deadline: Double, onEvent: @escaping IslandSink,
         onCancel: @escaping @Sendable (String) -> Void) {
        self.session = session
        self.deadline = deadline
        self.onEvent = onEvent
        self.onCancel = onCancel
    }

    func cancel() {
        webRequests.close()
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func check() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw FollowUpError.cancelled }
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw FollowUpError.timedOut }
    }

    func event(_ phase: IslandPhase, message: String = "", prompt: String = "", tool: String = "") -> IslandEvent {
        var metadata = ["source":"followup","followUp":"true","transcriptPath":session.metadata["transcriptPath"] ?? ""]
        if !turnID.isEmpty { metadata["turnID"] = turnID }
        return IslandEvent(agent:session.agent,sessionID:session.sessionID,phase:phase,cwd:session.cwd,title:session.title,
                           prompt:HookText.redact(prompt),message:HookText.redact(HookText.clean(message,max:32768,multiline:true)),
                           tool:tool,model:session.model,metadata:metadata)
    }

    func started(_ text: String) {
        submitted = true
        onEvent(event(.working,prompt:text),nil)
    }

    func failed(_ error: Error) {
        if submitted {
            let description = (error as? FollowUpError)?.localizedDescription ?? FollowUpError.failed.localizedDescription
            onEvent(event(.failed,message:description),nil)
        }
    }

    func execute(_ text: String, identity: FollowUpIdentity) throws -> String {
        let client = try FollowUpTransport(identity:identity)
        defer {
            for task in pending.values { onCancel(task.localID) }
            pending.removeAll()
            client.finish()
        }
        do {
            if session.agent == "codex" { try runCodex(client,text:text,identity:identity) }
            else { try runClaude(client,text:text,identity:identity) }
            webRequests.close()
            try check()
            let result = HookText.redact(HookText.clean(finalText,max:65536,multiline:true))
            onEvent(event(.completed,message:result),nil)
            return result
        } catch {
            webRequests.close()
            if submitted {
                if session.agent == "codex" && !turnID.isEmpty {
                    try? client.send(["id":90,"method":"turn/interrupt","params":["threadId":session.sessionID,"turnId":turnID]])
                } else if session.agent == "claude" {
                    try? client.send(["type":"control_request","request_id":UUID().uuidString,"request":["subtype":"interrupt"]])
                }
            }
            throw error
        }
    }

    func present(_ event: IslandEvent, id: String, web: FollowUpWebDestination? = nil,
                 reply: @escaping (IslandReply) -> HookJSON) throws {
        guard event.phase.interactive, !id.isEmpty, pending[id] == nil, pending.count < 20 else { throw FollowUpError.protocolError }
        let slot = ReplySlot()
        let localID = UUID().uuidString
        var item = event
        item.metadata["source"] = "followup"
        item.metadata["followUp"] = "true"
        item.metadata["requestID"] = localID
        item.metadata["transcriptPath"] = session.metadata["transcriptPath"]
        if !turnID.isEmpty { item.metadata["turnID"] = turnID }
        let expires = min(deadline,ProcessInfo.processInfo.systemUptime + 240)
        if let web {
            item.metadata["webElicitation"] = "true"
            try webRequests.register(web, for: item, until: expires)
        }
        pending[id] = FollowUpRequest(localID:localID,deadline:expires,slot:slot,response:reply)
        let isWeb = web != nil
        onEvent(item,{ [weak slot, weak webRequests] reply in
            guard let slot else { return }
            if isWeb {
                if let decision = webRequests?.consume(localID, reply: reply) { slot.set(decision) }
            } else {
                slot.set(reply)
            }
        })
    }

    func resolved(_ id: String) {
        guard let item = pending.removeValue(forKey:id) else { return }
        webRequests.remove(item.localID)
        onCancel(item.localID)
    }

    func pump(_ client: FollowUpTransport) throws -> HookJSON? {
        try check()
        for id in Array(pending.keys) {
            guard let task = pending[id] else { continue }
            guard ProcessInfo.processInfo.systemUptime < task.deadline else { throw FollowUpError.timedOut }
            if let answer = task.slot.value {
                try check()
                try client.send(task.response(answer))
                pending.removeValue(forKey:id)
            }
        }
        return try client.next()
    }

    func valid(_ reply: IslandReply, questions: [IslandQuestion]) -> Bool {
        reply.action == .answer && !questions.isEmpty && questions.allSatisfy { question in
            guard let texts = reply.answers[question.id], !texts.isEmpty,
                  question.multiSelect || texts.count == 1 else { return false }
            return texts.allSatisfy {
                !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && $0.utf8.count < 65536 &&
                    (question.allowText || question.options.map(\.label).contains($0))
            }
        }
    }
}
