import Foundation
import SQLite3
import Darwin
import IslandCore

/// All transcript stores use the system SQLite library. No file is created, migrated or checkpointed.
/// If WAL sharing is unavailable, the last committed main file is still readable without sidecars.
final class ReadStore {
    private let db: OpaquePointer
    private var schema: [String: Set<String>] = [:]
    private var statements: [String: OpaquePointer] = [:]

    init?(_ file: URL, stamp known: DatabaseStamp? = nil) {
        guard let stamp = known ?? DatabaseStamp(file), stamp.base.owner == getuid(), stamp.base.size > 0 else { return nil }
        let useWAL = stamp.wal?.owner == getuid() &&
            FileStamp(URL(fileURLWithPath: file.path + "-shm", isDirectory: false))?.owner == getuid()
        // SQLite NOFOLLOW rejects a path with a symlinked parent, including macOS /var
        // even when Foundation canonicalizes /private/var back to /var. Resolve the
        // containing directory only. A symlink in the final component remains forbidden.
        guard let parent = realpath(file.deletingLastPathComponent().path, nil) else { return nil }
        defer { free(parent) }
        let canonical = URL(fileURLWithPath: String(cString: parent), isDirectory: true).appendingPathComponent(file.lastPathComponent)
        guard FileStamp(canonical)?.inode == stamp.base.inode else { return nil }
        let uri = canonical.absoluteString + (useWAL ? "?mode=ro" : "?mode=ro&immutable=1")
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(uri, &database, flags, nil) == SQLITE_OK, let database,
              sqlite3_db_readonly(database, "main") == 1 else {
            if let database { sqlite3_close_v2(database) }
            return nil
        }
        db = database
        sqlite3_busy_timeout(db, 30)
        sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON;", nil, nil, nil)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(db)
    }

    /// A ReadStore lives for one refresh. Reuse the per-session queries only within
    /// that scan, releasing bindings and read locks even when a row limit stops early.
    private func statement(for query: String) -> OpaquePointer? {
        if let handle = statements[query] { return handle }
        var handle: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &handle, nil) == SQLITE_OK, let handle else { return nil }
        guard sqlite3_stmt_readonly(handle) == 1 else {
            sqlite3_finalize(handle)
            return nil
        }
        statements[query] = handle
        return handle
    }

    func rows(_ query: String, _ values: [String] = [], maxRows: Int = 128) -> [Object] {
        guard let handle = statement(for: query), sqlite3_bind_parameter_count(handle) == Int32(values.count) else { return [] }
        defer {
            sqlite3_reset(handle)
            sqlite3_clear_bindings(handle)
        }
        for (index, value) in values.enumerated() {
            let result = value.withCString { sqlite3_bind_text(handle, Int32(index + 1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            if result != SQLITE_OK { return [] }
        }
        let names = (0..<sqlite3_column_count(handle)).map { String(cString: sqlite3_column_name(handle, $0)) }
        var rows: [Object] = []
        while rows.count < maxRows && sqlite3_step(handle) == SQLITE_ROW {
            var row: Object = [:]
            for (index, name) in names.enumerated() {
                let i = Int32(index)
                switch sqlite3_column_type(handle, i) {
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(handle, i)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(handle, i)
                case SQLITE_TEXT:
                    let size = sqlite3_column_bytes(handle, i)
                    if size > 0, size <= 512 * 1_024, let bytes = sqlite3_column_text(handle, i) {
                        row[name] = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(size)), as: UTF8.self)
                    }
                default: break
                }
            }
            rows.append(row)
        }
        return rows
    }

    func columns(_ table: String) -> Set<String> {
        if let existing = schema[table] { return existing }
        let result = Set(rows("SELECT name FROM pragma_table_info(?)", [table]).map { $0.string("name") })
        schema[table] = result
        return result
    }
}

struct DatabaseFeed: Hashable {
    enum Kind: String { case orca, hermes, opencode, codex, goals, qwenwork, mimocode, antigravity, workbuddy, qwenDesktop }
    let kind: Kind
    let file: URL
}

struct DatabaseStamp: Equatable {
    let base: FileStamp
    let wal: FileStamp?
    init?(_ file: URL) {
        guard let stamp = FileStamp(file) else { return nil }
        base = stamp
        wal = FileStamp(URL(fileURLWithPath: file.path + "-wal", isDirectory: false))
    }
}

struct DatabaseCursor {
    let feed: DatabaseFeed
    var stamp: DatabaseStamp?
    var events: [String: IslandEvent] = [:]
    private var revisions: [String: String] = [:]

    init(_ feed: DatabaseFeed) { self.feed = feed }

    mutating func refresh(since: Date, now: Date, force: Bool = false) {
        guard let stamp = DatabaseStamp(feed.file), force || stamp != self.stamp,
              let db = ReadStore(feed.file, stamp: stamp) else { return }
        var next: [String: IslandEvent] = [:]
        var nextRevisions: [String: String] = [:]
        let records: [Object]
        switch feed.kind {
        case .orca: records = orcaRows(db)
        case .hermes: records = hermesRows(db, since: since)
        case .opencode, .qwenwork, .mimocode: records = openCodeRows(db, since: since)
        case .antigravity, .workbuddy, .qwenDesktop: records = desktopRows(db)
        case .goals:
            records = db.rows("""
                SELECT 'codex' AS agent, thread_id AS id, substr(objective, 1, 2000) AS objective,
                  status AS state, token_budget, tokens_used, time_used_seconds, updated_at_ms AS updated
                FROM thread_goals WHERE status='active' OR updated_at_ms >= ?
                ORDER BY updated_at_ms DESC LIMIT 256
                """, [MonitorTime.integer(since.timeIntervalSince1970 * 1000)], maxRows: 256)
        case .codex: records = codexRows(db, since: since)
        }
        for row in records {
            let id = row.string("id")
            let agent = row.string("agent")
            let key = agent + ":" + id
            guard !id.isEmpty, !agent.isEmpty,
                  let updated = MonitorTime.parse(row["updated"]),
                  updated >= since || (feed.kind == .orca && row.string("state") == "open") || (feed.kind == .goals && row.string("state") == "active")
            else { continue }
            let revision = [row.string("state"), row.string("title"), row.string("origin"), row.string("result"),
                            String(updated.timeIntervalSince1970), String(row.number("revision") ?? 0),
                            String(row.number("ended") ?? 0), String(row.number("pid") ?? 0)].joined(separator: "\n")
            nextRevisions[key] = revision
            // A goal's counters and objective can change without a new turn, state
            // or timestamp. The bounded goal query already contains the full row.
            if !force, feed.kind != .goals, revisions[key] == revision, let previous = events[key] {
                next[key] = previous
                continue
            }
            var record = SessionRecord(agent: agent, id: id, now: min(updated, now))
            record.event.cwd = row.string("cwd")
            record.event.model = row.string("model")
            record.title(row.string("title"))
            record.event.metadata.put("parentID", row.string("parent"))
            record.event.metadata.put("branch", row.string("branch"))
            record.event.metadata["database"] = feed.kind.rawValue
            record.event.metadata["transcriptPath"] = feed.file.path
            record.usage(row)
            switch feed.kind {
            case .orca: fillOrca(&record, db: db, row: row)
            case .hermes: fillHermes(&record, db: db, row: row)
            case .antigravity, .workbuddy, .qwenDesktop:
                fillDesktopRecord(&record,row:row)
            case .opencode, .qwenwork, .mimocode:
                fillOpenCode(&record, db: db, row: row)
                if feed.kind == .mimocode && feed.file.path.contains("/Application Support/") {
                    DesktopSource.label(&record.event,host:"MiMoCode")
                }
                if feed.kind == .qwenwork {
                    DesktopSource.label(&record.event,host:feed.file.path.contains(".qwenworkcn/") ? "千问办公" : "QwenWork")
                }
            case .goals:
                record.goal.consume(row,state:row.string("state"),at:updated)
            case .codex:
                record.origin(row.string("origin"))
                record.event.prompt = MonitorText.prompt(row.string("prompt"))
                record.event.metadata.put("role", row.string("role"))
                record.event.metadata.put("transcriptPath", row.string("path"))
                record.event.metadata.put("agentNickname", row.string("nickname"))
                if let total = row.number("tokens") { record.event.metadata["totalTokens"] = MonitorTime.integer(total) }
                // The thread index carries names and folder hints. It has no turn status.
                // The stream reducer combines this row with the current rollout before emitting.
            }
            if let snapshot = record.snapshot(modified: updated) { next[key] = snapshot }
        }
        // A live store can be between transactions or migrating. Never discard active
        // sessions on one inconclusive scan. A removed Orca tab is handled by the merger.
        if records.isEmpty && !events.isEmpty {
            let requires: [DatabaseFeed.Kind: String] = [.orca:"agent_session_tabs", .hermes:"sessions", .codex:"threads", .goals:"thread_goals"]
            if let table = requires[feed.kind], db.columns(table).isEmpty { return }
        }
        self.stamp = stamp
        events = next
        revisions = nextRevisions
    }

    private func codexRows(_ db: ReadStore, since: Date) -> [Object] {
        let columns = db.columns("threads")
        guard columns.isSuperset(of: ["id", "updated_at", "cwd"]) else { return [] }
        let fields: [(String, String)] = [
            ("rollout_path", "path"), ("title", "title"), ("model", "model"), ("agent_nickname", "nickname"),
            ("agent_role", "role"), ("tokens_used", "tokens"), ("git_branch", "branch"),
            ("originator", "origin"), ("first_user_message", "prompt"), ("attached_thread_parent_id", "parent")
        ]
        var selection = ["'codex' AS agent", "id", "cwd", "updated_at AS updated"]
        for (name, key) in fields where columns.contains(name) {
            if ["title", "first_user_message"].contains(name) { selection.append("substr(\(name),1,2400) AS \(key)") }
            else { selection.append("\(name) AS \(key)") }
        }
        if columns.contains("updated_at_ms") { selection.append("updated_at_ms AS revision") }
        let archived = columns.contains("archived") ? " AND archived = 0" : ""
        return db.rows("SELECT \(selection.joined(separator: ",")) FROM threads WHERE updated_at >= ?\(archived) ORDER BY updated_at DESC LIMIT 96",
                       [String(Int(since.timeIntervalSince1970))])
    }

    private func orcaRows(_ db: ReadStore) -> [Object] {
        let base = """
        SELECT t.session_id AS orcaID, t.tab_id AS tabID, json_extract(r.record_json, '$.provider') AS agent,
          coalesce(json_extract(r.record_json,'$.providerHandleChain[#-1].handle.threadId'),
                   json_extract(r.record_json,'$.providerHandleChain[#-1].handle.nativeId'),
                   json_extract(r.record_json,'$.providerConversationTitle.providerSessionId'), r.session_id) AS id,
          json_extract(r.record_json,'$.location.workspaceId') AS workspace,
          json_extract(r.record_json,'$.location.workspaceKind') AS workspaceKind,
          json_extract(r.record_json,'$.location.executionHostId') AS hostId,
          json_extract(r.record_json,'$.launchDirectory') AS cwd,
          substr(json_extract(r.record_json,'$.conversationName'),1,240) AS title,
          json_extract(r.record_json,'$.lastTurn.state') AS state,
          json_extract(r.record_json,'$.lastTurn.outcome') AS result,
          substr(json_extract(r.record_json,'$.lastTurn.prompt'),1,2200) AS prompt,
          substr(json_extract(r.record_json,'$.lastTurn.reply'),1,4400) AS reply,
          json_extract(r.record_json,'$.options.model') AS model,
          json_extract(r.record_json,'$.options.effort') AS effort,
          json_extract(r.record_json,'$.lastRunPlacement.agent.pid') AS pid,
          json_extract(r.record_json,'$.lastRunPlacement.agent.processStartTimeMs') AS processStart,
          json_extract(r.record_json,'$.lastRunPlacement.rootExited') AS exited,
          max(coalesce(s.last_activity_at,0), coalesce(json_extract(r.record_json,'$.lastTurn.at'),0),
            coalesce(json_extract(r.record_json,'$.updatedAt'),0)) AS updated, s.epoch, s.last_sequence AS revision
        FROM agent_session_tabs t JOIN agent_session_records r ON t.session_id=r.session_id
          LEFT JOIN journal_chat_state s ON s.session_id=r.session_id
        WHERE json_valid(r.record_json)
        ORDER BY updated DESC LIMIT 96
        """
        return db.rows(base)
    }

    private func fillOrca(_ record: inout SessionRecord, db: ReadStore, row: Object) {
        let id = row.string("orcaID")
        let state = row.string("state")
        record.host("Orca", "com.stablyai.orca")
        record.event.metadata["orca_session_id"] = id
        record.event.metadata["orca_title"] = record.event.title
        record.event.metadata.put("orca_tab_id", row.string("tabID"))
        record.event.metadata.put("orca_workspace_id", row.string("workspace"))
        record.event.metadata.put("orca_workspace_kind", row.string("workspaceKind"))
        record.event.metadata.put("effort", row.string("effort"))
        if record.event.cwd.isEmpty, let last = row.string("workspace").components(separatedBy: "::").last, last.hasPrefix("/") {
            record.event.cwd = last
        }
        let host = row.string("hostId")
        if !host.isEmpty, host != "local", host != "local-default" {
            // Never treat a remote PID as the PID of a local process.
            record.event.metadata["remote"] = host
        } else if row.number("exited") != 1, let pid = row.number("pid"), let started = row.number("processStart"), started > 0 {
            record.event.metadata["pid"] = MonitorTime.integer(pid)
            record.event.metadata["pidStartedMS"] = MonitorTime.integer(started)
        }
        record.event.prompt = MonitorText.prompt(row.string("prompt"))
        record.event.message = MonitorText.clean(row.string("reply"))
        let savedTime = record.event.timestamp
        let epoch = MonitorTime.integer(row.number("epoch") ?? 0)
        let args = [id, epoch]
        let marker = db.rows("""
            SELECT ordinal, lifecycle_state AS state,
              json_extract(payload_json, '$.body.contextUsage.used.usedTokens') AS used,
              json_extract(payload_json, '$.body.contextUsage.used.windowTokens') AS capacity,
              json_extract(payload_json, '$.body.contextUsage.used.percentage') AS percent,
              json_extract(payload_json, '$.body.contextUsage.used.model') AS model
            FROM journal_items WHERE session_id=? AND epoch=? AND hidden=0 AND kind='turn' AND root=1
            ORDER BY ordinal DESC LIMIT 1
            """, args).first ?? [:]
        let from = MonitorTime.integer(marker.number("ordinal") ?? 0)
        if let used = marker.number("used") {
            record.usage(["used": used], limit: marker.number("capacity"))
        } else if let percentage = marker.number("percent") {
            record.event.metadata["contextPercent"] = MonitorTime.integer(min(100, percentage))
        }
        if record.event.model.isEmpty { record.event.model = marker.string("model") }
        let latest = db.rows("""
            SELECT kind, message_role AS role, lifecycle_state AS state,
              substr(json_extract(payload_json,'$.body.blocks[0].text'),1,4400) AS text,
              json_extract(payload_json,'$.body.name') AS name,
              substr(json_extract(payload_json,'$.body.input.command'),1,2000) AS command,
              json_extract(payload_json,'$.body.path') AS path,
              substr(json_extract(payload_json,'$.body.patch.head'),1,24576) AS patch
            FROM journal_items
            WHERE session_id=? AND epoch=? AND hidden=0 AND root=1 AND ordinal >= ?
              AND (kind IN ('tool-call','diff') OR (kind='message' AND message_role IN ('user','assistant')))
            ORDER BY ordinal DESC LIMIT 12
            """, args + [from])
        var seenUser = false
        var seenAssistant = false
        var seenDiff = false
        for item in latest {
            switch item.string("kind") {
            case "message":
                if item.string("role") == "assistant", !seenAssistant, !item.string("text").isEmpty {
                    record.event.message = MonitorText.clean(item.string("text"))
                    seenAssistant = true
                }
                if item.string("role") == "user", !seenUser, !item.string("text").isEmpty {
                    record.event.prompt = MonitorText.prompt(item.string("text"))
                    seenUser = true
                }
            case "diff":
                record.recordFile(item.string("path"))
                if !seenDiff && !item.string("patch").isEmpty { record.recordDiff(item.string("patch")); seenDiff = true }
            case "tool-call":
                if record.event.tool.isEmpty && ["running", "pending"].contains(item.string("state")) {
                    record.tool(item.string("name"), input: ["command": item.string("command")], at: nil)
                }
            default: break
            }
        }
        if state == "open" || (state.isEmpty && marker.string("state") == "running") {
            if !record.event.phase.interactive { record.event.phase = .working }
            let pending = db.rows("""
                SELECT kind, substr(json_extract(payload_json,'$.body'),1,32768) AS body
                FROM journal_items WHERE session_id=? AND epoch=? AND hidden=0
                  AND kind IN ('approval','question') AND lifecycle_state='pending'
                ORDER BY sequence DESC LIMIT 1
                """, args).first
            if let pending {
                let body = MonitorJSON.object(pending.string("body"))
                if pending.string("kind") == "question" {
                    record.questions(body.objects("questions").isEmpty ? [body] : body.objects("questions"), at: nil)
                } else {
                    if !body.string("toolName", "name").isEmpty {
                        record.tool(body.string("toolName", "name"), input: body.object("input"), at: nil)
                    }
                    record.event.phase = .approval
                }
            }
        } else {
            switch row.string("result").nonEmpty ?? marker.string("state") {
            case "success", "completed": record.event.phase = .completed
            case "error", "failed", "failure": record.event.phase = .failed
            default: record.event.phase = .idle
            }
        }
        record.event.timestamp = savedTime
    }

    private func hermesRows(_ db: ReadStore, since: Date) -> [Object] {
        let columns = db.columns("sessions")
        guard columns.isSuperset(of: ["id", "started_at"]) else { return [] }
        let fields = ["cwd": "cwd", "title": "title", "model": "model", "parent_session_id": "parent",
                      "ended_at": "ended", "end_reason": "result", "message_count": "revision", "input_tokens": "inputTokens",
                      "output_tokens": "outputTokens", "git_branch": "branch", "source": "origin"]
        let activity = columns.contains("last_activity_at") ? "coalesce(last_activity_at, ended_at, started_at)" :
            "coalesce((SELECT max(timestamp) FROM messages WHERE session_id=s.id),started_at)"
        var selection = ["'hermes' AS agent", "id", "\(activity) AS updated"]
        for (name, alias) in fields where columns.contains(name) { selection.append("\(name) AS \(alias)") }
        let filters = ["hidden", "archived"].filter(columns.contains).map { " AND coalesce(\($0),0) = 0" }.joined()
        return db.rows("SELECT \(selection.joined(separator: ",")) FROM sessions s WHERE \(activity) >= CAST(? AS REAL)\(filters) ORDER BY updated DESC LIMIT 64",
                       [String(Int(since.timeIntervalSince1970))])
    }

    private func fillHermes(_ record: inout SessionRecord, db: ReadStore, row: Object) {
        let columns = db.columns("messages")
        let extra = ["tool_name", "tool_calls", "finish_reason"].filter(columns.contains).map { ",substr(\($0),1,4096) AS \($0)" }.joined()
        let visible = columns.contains("active") ? " AND active != 0" : ""
        let rows = db.rows("SELECT role,substr(content,1,4600) AS content,timestamp\(extra) FROM messages WHERE session_id=? AND role IN ('user','assistant','tool')\(visible) ORDER BY timestamp DESC LIMIT 12", [row.string("id")])
        let saved = record.event.timestamp
        for message in rows.reversed() {
            let role = message.string("role")
            let text = message.string("content")
            let content = (text.first == "[" ? try? JSONSerialization.jsonObject(with: Data(text.utf8)) : nil) ?? text
            if role == "user" { record.user(MonitorJSON.text(content), at: nil) }
            else if role == "assistant" {
                let calls = message.string("tool_calls")
                let value = (try? JSONSerialization.jsonObject(with: Data(calls.utf8))) as? [Object]
                if let call = value?.last {
                    let function = call.object("function")
                    record.tool(function.string("name"), input: MonitorJSON.object(function.string("arguments")), at: nil)
                } else { record.assistant(MonitorJSON.text(content), at: nil, finished: true) }
            } else if role == "tool" { record.finishTool(at: nil) }
        }
        if row.number("ended") != nil {
            record.event.phase = ["failed", "error"].contains(row.string("result")) ? .failed : .completed
        }
        record.event.timestamp = saved
        record.event.metadata.put("channel", row.string("origin"))
        if row.string("origin").lowercased().contains("orca") { record.host("Orca", "com.stablyai.orca") }
    }

    private func openCodeRows(_ db: ReadStore, since: Date) -> [Object] {
        var rows: [Object] = []
        var seen = Set<String>()
        for table in ["session_v2", "session"] {
            let columns = db.columns(table)
            guard columns.isSuperset(of: ["id", "directory", "time_updated"]) else { continue }
            let fields = ["title": "title", "model": "model", "parent_id": "parent", "tokens_input": "inputTokens",
                          "tokens_output": "outputTokens", "time_idle": "ended", "idle_outcome": "result"]
            let agent = feed.kind == .qwenwork ? "qwenwork" : (feed.kind == .mimocode ? "mimocode" : "opencode")
            var selection = ["'\(agent)' AS agent", "id", "directory AS cwd", "time_updated AS updated", "'\(table)' AS origin"]
            for (name, alias) in fields where columns.contains(name) { selection.append("\(name) AS \(alias)") }
            let archived = columns.contains("time_archived") ? " AND time_archived IS NULL" : ""
            let batch = db.rows("SELECT \(selection.joined(separator: ",")) FROM \(table) WHERE time_updated >= ?\(archived) ORDER BY time_updated DESC LIMIT 48",
                                [String(Int(since.timeIntervalSince1970 * 1000))])
            for row in batch where seen.insert(row.string("id")).inserted { rows.append(row) }
        }
        return rows
    }

    private func fillOpenCode(_ record: inout SessionRecord, db: ReadStore, row: Object) {
        let id = row.string("id")
        let saved = record.event.timestamp
        if record.event.model.first == "{" { record.event.model = MonitorJSON.object(record.event.model).string("id", "modelID") }
        let second = row.string("origin") == "session_v2"
        let query = second ?
            "SELECT type,data FROM session_message WHERE session_id=? AND type IN ('assistant','user') ORDER BY seq DESC LIMIT 8" :
            "SELECT id,data FROM message WHERE session_id=? ORDER BY time_created DESC LIMIT 8"
        for message in db.rows(query, [id]).reversed() {
            let body = MonitorJSON.object(message.string("data"))
            let role = message.string("type").nonEmpty ?? body.string("role")
            let parts = second ? body.objects("content") :
                db.rows("SELECT data FROM part WHERE session_id=? AND message_id=? AND json_extract(data,'$.type') IN ('text','tool','patch') ORDER BY time_created LIMIT 24", [id, message.string("id")]).map { MonitorJSON.object($0.string("data")) }
            if role == "user" {
                record.user(body.string("text").nonEmpty ?? MonitorJSON.text(parts), at: nil)
            } else if role == "assistant" {
                let model = body.object("model").string("id", "modelID").nonEmpty ?? body.string("modelID")
                if !model.isEmpty { record.event.model = model }
                let counts = body.object("tokens")
                let timing = body.object("time")
                if let start = MonitorTime.parse(timing["created"]), let end = MonitorTime.parse(timing["completed"]), end > start {
                    record.meter.start(start)
                    record.meter.consume(counts,time:end,turn:true)
                }
                if let window = body.number("contextWindow", "model_context_window") { record.usage(counts,limit:window) }
                else if record.event.metadata["inputTokens"] == nil { record.usage(counts) }
                let done = body.object("time").number("completed") != nil && !["tool-calls", "tool_calls"].contains(body.string("finish"))
                record.assistant(MonitorJSON.text(parts), at: nil, finished: done)
                for element in parts {
                    if element.string("type") == "patch" {
                        for file in (element["files"] as? [String] ?? []) { record.recordFile(file) }
                    } else if element.string("type") == "tool" {
                        let state = element.object("state")
                        let pending = ["running", "pending", "waiting"].contains(state.string("status", "type"))
                        let currentPhase = record.event.phase
                        record.tool(element.string("name", "tool"), input: state.object("input"), at: nil)
                        if !pending { record.event.phase = currentPhase }
                    }
                }
                if body["error"] is Object { record.event.phase = .failed }
            }
        }
        let tasks = db.rows("SELECT content,status FROM todo WHERE session_id=? ORDER BY position LIMIT 48", [id])
        record.tasks(tasks)
        if let ended = row.number("ended"), ended > 0 {
            record.event.phase = ["error", "failed"].contains(row.string("result")) ? .failed : .completed
        }
        record.event.timestamp = saved
    }
}
