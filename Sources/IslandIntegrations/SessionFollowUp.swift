import Darwin
import Foundation
import IslandCore

public enum FollowUpError: Error, LocalizedError, Sendable {
    case confirmation, unsupported, invalidMessage, expired, busy, missing, unverified, trust, unavailable, rejected
    case timedOut, cancelled, protocolError, interrupted, failed

    public var errorDescription: String? {
        let t = IslandText.t
        switch self {
        case .confirmation: return t("发送前请确认会话、目录和消息。","Confirm the session, project and message before sending.")
        case .unsupported: return t("只支持已结束当前回合的本机 Codex 和 Claude Code CLI 会话。","Only finished local Codex and Claude Code CLI turns are eligible.")
        case .invalidMessage: return t("请输入非空文字，最多 16 KiB。","Enter a nonempty message of up to 16 KiB.")
        case .expired: return t("会话已过期或有更新，请回到原终端确认。","This session expired or changed. Check the original terminal.")
        case .busy: return t("会话仍在运行或被占用，请回到原终端。","The session is busy. Return to its terminal.")
        case .missing: return t("找不到原会话记录或工作目录。","The original transcript or project is missing.")
        case .unverified: return t("无法核实原会话，请在原终端继续。","Unable to verify the session. Continue in its terminal.")
        case .trust: return t("请先在 Claude Code 中确认项目受信。","First confirm workspace trust in Claude Code.")
        case .unavailable: return t("未找到对应的本机 CLI。","The matching local CLI was not found.")
        case .rejected: return t("原客户端不支持安全续接此会话。","The client could not safely resume this session.")
        case .timedOut: return t("等待超时，请先查看原会话，避免重复发送。","Timed out. Check the original session before retrying.")
        case .cancelled: return t("已取消等待，请在原会话确认结果。","Cancelled. Check the original session for the result.")
        case .protocolError: return t("客户端响应不符合预期，已停止。","Unexpected client response. The process was stopped.")
        case .interrupted: return t("连接已断开，重试前请先确认原会话。","Connection closed. Check the session before retrying.")
        case .failed: return t("CLI 未能完成本轮，请查看原会话。","The CLI did not finish this turn. Check the original session.")
        }
    }
}

/// A single, explicitly confirmed follow-up to a local conversation. This API
/// intentionally has no CLI or socket command. Its caller chooses a trusted
/// IslandEvent from the live board and asks for consent for each new message.
public final class SessionFollowUp: @unchecked Sendable {
    let paths: IntegrationPaths
    let executables: [String:URL]
    let duration: TimeInterval
    private let lock = NSLock()
    private var running: [String:FollowUpRun] = [:]
    static let maxAge: TimeInterval = 24 * 60 * 60

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, root: URL? = nil) {
        paths = IntegrationPaths(home:home,root:root)
        duration = 900
        executables = [:]
    }

    // For protocol tests only. Never allow a client selected inside a session
    // to become an executable, or use the real config in a simulated home.
    init(home: URL, testing executables: [String:URL], duration: TimeInterval = 5) {
        paths = IntegrationPaths(home:home)
        self.duration = duration
        self.executables = executables
    }

    public func availability(for session: IslandEvent) -> String? {
        do {
            try preliminary(session)
            lock.lock()
            defer { lock.unlock() }
            return running[session.key] == nil ? nil : FollowUpError.busy.localizedDescription
        } catch { return error.localizedDescription }
    }

    private func webRequests(for event: IslandEvent) -> FollowUpWebRequests? {
        lock.withLock { running[event.key]?.webRequests }
    }

    public func webRequest(for event: IslandEvent) -> FollowUpWebRequest? {
        webRequests(for: event)?.info(for: event)
    }

    /// Call only from a local user gesture. Show the complete URL in
    /// confirm, then hand it to the external browser in open.
    @discardableResult
    public func openWebRequest(for event: IslandEvent, confirm: (URL) -> Bool, open: (URL) -> Bool) -> Bool {
        webRequests(for: event)?.open(for: event, confirm: confirm, open: open) == true
    }

    /// Pass this one-time reply directly to the original pending request.
    public func webConfirmation(for event: IslandEvent) -> IslandReply? {
        webRequests(for: event)?.confirmation(for: event)
    }

    private func preliminary(_ session: IslandEvent) throws {
        let fields = session.metadata
        guard ["codex","claude"].contains(session.agent), UUID(uuidString:session.sessionID) != nil,
              ["hook","log","followup"].contains(fields["source"] ?? ""), session.parentKey == nil,
              !(["remote","remoteID","sshHost","orca_session_id","orca_tab_id","orca_terminal_handle","role",
                  "desktopThread","desktopApp","requestID","agentNickname","account"].contains { fields[$0]?.nonempty != nil })
        else { throw FollowUpError.unsupported }
        if let declared = fields["declaredID"], declared.lowercased() != session.sessionID.lowercased() {
            throw FollowUpError.unverified
        }
        let host = [fields["hostBundleID"],fields["bundle_id"],fields["host"],fields["originator"]]
            .compactMap { $0 }.joined(separator:" ").lowercased()
        if ["orca","codex.app","com.openai.codex","com.anthropic.claudefordesktop","claude desktop","cowork","conductor","t3code","paseo","ssh"].contains(where:host.contains) {
            throw FollowUpError.unsupported
        }
        guard !session.phase.active, !session.isAttention else { throw FollowUpError.busy }
        guard [.completed,.failed,.idle].contains(session.phase) else { throw FollowUpError.unsupported }
        guard session.cwd.hasPrefix("/"), session.cwd != "/", session.cwd.utf8.count < 4096,
              let transcript = fields["transcriptPath"], transcript.hasPrefix("/"), transcript.hasSuffix(".jsonl"),
              transcript.utf8.count < 4096, !transcript.contains("\0"), !session.cwd.contains("\0")
        else { throw FollowUpError.missing }
        let elapsed = -session.timestamp.timeIntervalSinceNow
        guard elapsed >= -10, elapsed < Self.maxAge else { throw FollowUpError.expired }
    }

    public func cancel(_ key: String) {
        lock.lock()
        let run = running[key]
        lock.unlock()
        run?.cancel()
    }

    public func cancelAll() {
        lock.lock()
        let tasks = Array(running.values)
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    private func reserve(_ session: IslandEvent, run: FollowUpRun) throws {
        lock.lock()
        defer { lock.unlock() }
        guard running[session.key] == nil else { throw FollowUpError.busy }
        running[session.key] = run
    }

    private func release(_ session: IslandEvent, run: FollowUpRun) {
        lock.lock()
        defer { lock.unlock() }
        if running[session.key] === run { running.removeValue(forKey:session.key) }
    }

    public func send(_ text: String, to session: IslandEvent, confirmed: Bool,
                     onEvent: @escaping IslandSink, onCancel: @escaping @Sendable (String) -> Void = { _ in }) async throws -> String {
        guard confirmed else { throw FollowUpError.confirmation }
        guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, text.utf8.count <= 16384,
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) || [9,10,13].contains($0.value) })
        else { throw FollowUpError.invalidMessage }
        try preliminary(session)
        let run = FollowUpRun(session:session,deadline:ProcessInfo.processInfo.systemUptime + duration,
                              onEvent:onEvent,onCancel:onCancel)
        try reserve(session,run:run)
        defer { release(session,run:run) }
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { completion in
                DispatchQueue.global(qos:.userInitiated).async { [self] in
                    do {
                        try run.check()
                        let verified = try FollowUpIdentity(session:session,paths:paths,testing:executables)
                        try run.check()
                        let final = try run.execute(text,identity:verified)
                        completion.resume(returning:final)
                    } catch {
                        run.failed(error)
                        completion.resume(throwing:error)
                    }
                }
            }
        }, onCancel: { run.cancel() })
    }
}

/// Hold an independent same-session lock and verify path ownership and the
/// most recent recorded lifecycle transition without reading tool output.
final class FollowUpIdentity {
    let paths: IntegrationPaths
    let session: IslandEvent
    let directory: URL
    let cli: URL
    let configRoot: URL
    let transcript: URL
    private var lockFD: Int32 = -1
    private var original = stat()
    private var project = stat()

    init(session: IslandEvent, paths: IntegrationPaths, testing: [String:URL]) throws {
        self.session = session
        self.paths = paths
        let real = paths.home.path == FileManager.default.homeDirectoryForCurrentUser.path
        let raw = session.metadata["transcriptPath"] ?? ""
        let agent = session.agent
        directory = URL(fileURLWithPath:session.cwd,isDirectory:true).standardizedFileURL
        transcript = URL(fileURLWithPath:raw).standardizedFileURL
        configRoot = paths.home.appendingPathComponent("." + agent)
        if real {
            let search = [paths.home.appendingPathComponent(".local/bin/" + agent),
                          URL(fileURLWithPath:"/opt/homebrew/bin/" + agent),
                          URL(fileURLWithPath:"/usr/local/bin/" + agent)]
            guard let located = search.first(where:{ FileManager.default.isExecutableFile(atPath:$0.path) }) else {
                throw FollowUpError.unavailable
            }
            cli = located.resolvingSymlinksInPath()
        } else {
            guard let mock = testing[agent], mock.path.hasPrefix(paths.home.path + "/") else { throw FollowUpError.unavailable }
            cli = mock
        }
        var binaryInfo = stat()
        guard lstat(cli.path,&binaryInfo) == 0, binaryInfo.st_mode & S_IFMT == S_IFREG,
              binaryInfo.st_uid == geteuid() || binaryInfo.st_uid == 0,
              binaryInfo.st_mode & 0o002 == 0, FileManager.default.isExecutableFile(atPath:cli.path)
        else { throw FollowUpError.unavailable }
        let sessions = configRoot.appendingPathComponent(agent == "codex" ? "sessions" : "projects")
        let prefix = sessions.standardizedFileURL.path + "/"
        guard transcript.path.hasPrefix(prefix),
              transcript.resolvingSymlinksInPath().path == paths.home.resolvingSymlinksInPath()
                .appendingPathComponent(String(transcript.path.dropFirst(paths.home.path.count + 1))).path else {
            throw FollowUpError.unverified
        }
        let filename = transcript.lastPathComponent.lowercased()
        let suffix = session.sessionID.lowercased() + ".jsonl"
        let valid = agent == "codex" ? filename.hasPrefix("rollout-") && filename.hasSuffix("-" + suffix) : filename == suffix
        guard valid, !transcript.path.contains("/subagents/"), !transcript.path.contains("/agent-") else { throw FollowUpError.unverified }
        guard lstat(directory.path,&project) == 0, project.st_mode & S_IFMT == S_IFDIR, project.st_uid == geteuid(),
              project.st_mode & 0o002 == 0 else { throw FollowUpError.missing }
        try IntegrationFiles.ownedDirectory(configRoot,create:false)
        try IntegrationFiles.ownedDirectory(paths.root)
        let locks = paths.root.appendingPathComponent("follow-up")
        try IntegrationFiles.ownedDirectory(locks,requirePrivate:true)
        do {
            lockFD = try IntegrationFiles.lock(locks.appendingPathComponent(agent + "-" + session.sessionID.lowercased() + ".lock"))
        } catch { throw FollowUpError.busy }
        do {
            try verifyLog()
            if agent == "claude" { try verifyClaudeTrust() }
            try checkOccupied()
            try recheck()
        } catch {
            close(lockFD)
            lockFD = -1
            throw error
        }
    }

    deinit { if lockFD >= 0 { close(lockFD) } }

    func recheck() throws {
        var current = stat(), cwd = stat()
        guard lstat(directory.path,&cwd) == 0, cwd.st_ino == project.st_ino, cwd.st_dev == project.st_dev,
              lstat(transcript.path,&current) == 0, current.st_ino == original.st_ino,
              current.st_dev == original.st_dev, current.st_size == original.st_size,
              current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec else { throw FollowUpError.expired }
    }

    private func verifyLog() throws {
        let fd = open(transcript.path,O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw FollowUpError.missing }
        defer { close(fd) }
        guard fstat(fd,&original) == 0, original.st_mode & S_IFMT == S_IFREG, original.st_uid == geteuid(),
              original.st_mode & 0o022 == 0, original.st_nlink == 1, original.st_size > 0
        else { throw FollowUpError.unverified }
        let modified = Date(timeIntervalSince1970:Double(original.st_mtimespec.tv_sec) + Double(original.st_mtimespec.tv_nsec)/1e9)
        guard -modified.timeIntervalSinceNow <= SessionFollowUp.maxAge,
              modified.timeIntervalSince(session.timestamp) <= 5 else { throw FollowUpError.expired }
        let input = FileHandle(fileDescriptor:fd,closeOnDealloc:false)
        let limit = 1 << 20
        let head = try input.read(upToCount:limit) ?? Data()
        let start = max(0, original.st_size - Int64(limit))
        try input.seek(toOffset:UInt64(start))
        let tail = try input.read(upToCount:limit) ?? Data()
        guard tail.last == 10 else { throw FollowUpError.busy }
        func object(_ row: Data) -> HookJSON? { try? JSONSerialization.jsonObject(with:row) as? HookJSON }
        let rows = tail.split(separator:10).dropFirst(start > 0 ? 1 : 0)
        if session.agent == "codex" {
            guard let first = head.split(separator:10,maxSplits:1).first, let record = object(first),
                  record.text("type") == "session_meta" else { throw FollowUpError.unverified }
            let metadata = record.dict("payload")
            guard metadata.text("id","thread_id").lowercased() == session.sessionID.lowercased(),
                  ["cli","exec"].contains(metadata.text("source")),
                  metadata.text("parent_thread_id","forked_from_id","agent_role").isEmpty,
                  sameDirectory(metadata.text("cwd")) else { throw FollowUpError.unverified }
            for raw in rows.reversed() {
                guard let row = object(raw) else { throw FollowUpError.unverified }
                guard row.text("type") == "event_msg" else {
                    if ["turn_context","session_meta","response_item"].contains(row.text("type")) { throw FollowUpError.busy }
                    continue
                }
                let event = row.dict("payload")
                if ["token_count","context_compacted"].contains(event.text("type")) { continue }
                if ["task_complete","turn_complete","turn_completed","turn_aborted","task_aborted","turn_interrupted","turn_failed","task_failed"].contains(event.text("type")) {
                    if let selected = session.metadata["turnID"]?.nonempty, let stored = event.text("turn_id").nonempty, selected != stored {
                        throw FollowUpError.expired
                    }
                    return
                }
                throw FollowUpError.busy
            }
        } else {
            for raw in rows.reversed() {
                guard let row = object(raw) else { throw FollowUpError.unverified }
                let type = row.text("type")
                if ["user","tool_result","tool_use"].contains(type) { throw FollowUpError.busy }
                guard type == "assistant" else { continue }
                guard row.text("sessionId","session_id").lowercased() == session.sessionID.lowercased(),
                      sameDirectory(row.text("cwd")), !row.boolean("isSidechain"), row.text("agentId").isEmpty,
                      ["","cli"].contains(row.text("entrypoint")),
                      ["end_turn","stop_sequence"].contains(row.dict("message").text("stop_reason"))
                else { throw FollowUpError.unverified }
                return
            }
        }
        throw FollowUpError.busy
    }

    func sameDirectory(_ value: String) -> Bool {
        guard value.hasPrefix("/"), !value.contains("\0") else { return false }
        return URL(fileURLWithPath:value).resolvingSymlinksInPath().path == directory.resolvingSymlinksInPath().path
    }

    private func verifyClaudeTrust() throws {
        // Noninteractive Claude cannot present its workspace trust dialog.
        // Accept only the exact project previously approved in Claude itself.
        let settings = paths.home.appendingPathComponent(".claude.json")
        guard let data = try? IntegrationFiles.read(settings,limit:16 << 20),
              let value = try? JSONSerialization.jsonObject(with:data) as? HookJSON,
              let projects = value["projects"] as? HookJSON else { throw FollowUpError.trust }
        let absolute = directory.resolvingSymlinksInPath().path
        guard projects.dict(absolute,directory.path).boolean("hasTrustDialogAccepted") else { throw FollowUpError.trust }
    }

    private func checkOccupied() throws {
        if let number = session.metadata["pid"], let pid = Int32(number), pid > 1 {
            var row = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&row,size) == size && row.pbi_uid == geteuid() {
                let started = row.pbi_start_tvsec * 1000 + row.pbi_start_tvusec / 1000
                if let known = session.metadata["pidStartedMS"], String(started) != known { throw FollowUpError.expired }
                throw FollowUpError.busy
            }
        }
        if session.agent == "claude" {
            let directory = configRoot.appendingPathComponent("sessions")
            for file in ((try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)) ?? []).prefix(1024) {
                guard file.pathExtension == "json", let pid = Int32(file.deletingPathExtension().lastPathComponent), pid > 1,
                      kill(pid,0) == 0, let data = try? IntegrationFiles.read(file,limit:65536),
                      let info = try? JSONSerialization.jsonObject(with:data) as? HookJSON else { continue }
                if info.text("sessionId","session_id").lowercased() == session.sessionID.lowercased() { throw FollowUpError.busy }
            }
        }
        // Check existing open handles after closing our own read descriptor.
        // Ask for PIDs only. Do not inspect other processes' command lines.
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath:"/usr/sbin/lsof")
        tool.arguments = ["-nP","-t","--",transcript.path]
        tool.standardInput = FileHandle.nullDevice
        tool.standardOutput = FileHandle.nullDevice
        tool.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value:0)
        tool.terminationHandler = { _ in done.signal() }
        try tool.run()
        guard done.wait(timeout:.now() + 3) == .success else {
            if tool.isRunning { tool.terminate() }
            throw FollowUpError.busy
        }
        guard tool.terminationReason == .exit, tool.terminationStatus == 1 else { throw FollowUpError.busy }
    }
}
