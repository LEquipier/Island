import Foundation
import IslandCore

extension DatabaseCursor {
    /// No account records or settings are queried. Only the public-facing names,
    /// directories, status and stable IDs from recognized session tables are used.
    func desktopRows(_ db: ReadStore) -> [Object] {
        if feed.kind == .antigravity {
            let columns = db.columns("conversation_summaries")
            guard columns.isSuperset(of: ["conversation_id","last_modified_time","status"]) else { return [] }
            var fields = ["'antigravity' AS agent","conversation_id AS id","last_modified_time AS updated","status AS state"]
            for (column, alias) in ["step_count":"revision", "title":"title","workspace_uris":"workspaces",
                                     "parent_conversation_id":"parent","not_fully_idle":"active","killed":"killed"] where columns.contains(column) {
                fields.append("\(column) AS \(alias)")
            }
            return db.rows("SELECT " + fields.joined(separator:",") + " FROM conversation_summaries ORDER BY last_modified_time DESC LIMIT 80")
        }
        if feed.kind == .workbuddy {
            let cols = db.columns("sessions")
            guard let id = ["session_id","conversation_id","id","sessionId"].first(where: cols.contains),
                  let timestamp = ["updated_at","last_message_at","updatedAt","last_activity_at"].first(where: cols.contains) else { return [] }
            var fields = ["'workbuddy' AS agent", "\(id) AS id", "\(timestamp) AS updated"]
            for (source, target) in [("title","title"),("cwd","cwd"),("model","model"),("status","state"),("parent_session_id","parent")] where cols.contains(source) {
                fields.append("\(source) AS \(target)")
            }
            if cols.contains("deleted_at") { fields.append("deleted_at AS removed") }
            if cols.contains("archived_at") { fields.append("archived_at AS archived") }
            return db.rows("SELECT " + fields.joined(separator:",") + " FROM sessions ORDER BY \(timestamp) DESC LIMIT 96")
        }
        let chats = db.columns("chats")
        let sub = db.columns("sub_chats")
        let projects = db.columns("projects")
        guard chats.contains("id"), let updated = ["updated_at","updatedAt","last_activity_at"].first(where:chats.contains) else { return [] }
        let chatID = ["chat_id","chatId"].first(where:sub.contains)
        let hasSub = chatID != nil && sub.contains("id")
        let project = ["project_id","projectId"].first(where:chats.contains)
        let hasProject = project != nil && projects.contains("id")
        let family = feed.file.path.contains("QoderWork") ? "qoderwork" : "qwenwork"
        var fields = ["'\(family)' AS agent","c.id AS chatID"]
        var tables = "chats c"
        if hasSub, let chatID {
            tables += " LEFT JOIN sub_chats s ON s.\(chatID)=c.id"
            fields.append("s.id AS subID")
            if let session = ["session_id","sessionId"].first(where:sub.contains) {
                fields.append("coalesce(nullif(s.\(session),''),s.id,c.id) AS id")
            } else { fields.append("coalesce(s.id,c.id) AS id") }
            if let stamp = ["updated_at","updatedAt"].first(where:sub.contains) {
                fields.append("coalesce(s.\(stamp),c.\(updated)) AS updated")
            } else { fields.append("c.\(updated) AS updated") }
        } else {
            fields.append("c.id AS id")
            fields.append("c.\(updated) AS updated")
        }
        if hasProject, let project { tables += " LEFT JOIN projects p ON p.id=c.\(project)" }
        let labels = ["title","name"]
        let folders = ["cwd","worktree_path","worktreePath","workspace_path","workspacePath","path","directory"]
        func field(_ names: [String], includeProject: Bool = false) -> String? {
            var values = [String]()
            if hasSub, let field = names.first(where:sub.contains) { values.append("s.\(field)") }
            if let field = names.first(where:chats.contains) { values.append("c.\(field)") }
            if includeProject && hasProject, let field = names.first(where:projects.contains) { values.append("p.\(field)") }
            return values.count > 1 ? "coalesce(" + values.joined(separator:",") + ")" : values.first
        }
        if let title = field(labels) { fields.append("\(title) AS title") }
        if let cwd = field(folders,includeProject:true) { fields.append("\(cwd) AS cwd") }
        if let status = field(["status","state"]) { fields.append("\(status) AS state") }
        if let model = field(["model","model_name","modelName"]) { fields.append("\(model) AS model") }
        if let removed = field(["deleted_at","deletedAt","is_deleted","isDeleted"]) { fields.append("\(removed) AS removed") }
        if let archive = field(["archived_at","archivedAt","is_archived","isArchived"]) { fields.append("\(archive) AS archived") }
        return db.rows("SELECT \(fields.joined(separator:",")) FROM \(tables) ORDER BY updated DESC LIMIT 96")
    }

    func fillDesktopRecord(_ record: inout SessionRecord, row: Object) {
        let state = row.string("state").lowercased()
        if feed.kind == .antigravity {
            let raw = row.string("workspaces")
            let values = (try? JSONDecoder().decode([String].self, from:Data(raw.utf8))) ?? raw.split(separator:",").map(String.init)
            if let first = values.first, let location = URL(string:first), location.isFileURL,
               location.host?.isEmpty != false || location.host == "localhost" {
                record.event.cwd = location.path
            }
            if feed.file.path.contains("/antigravity-ide/") { record.host("Antigravity IDE","com.google.antigravity-ide") }
            else if feed.file.path.contains("/antigravity/") { record.host("Antigravity",JumpHost.antigravity) }
            if row.number("killed") == 1 { record.event.phase = .ended }
            else if state.contains("wait") || state.contains("blocked") { record.event.phase = .waiting }
            else if state.contains("running") || row.number("active") == 1 { record.event.phase = .working }
            else if state.contains("failed") || state.contains("error") { record.event.phase = .failed }
            else { record.event.phase = .idle }
            if let steps = row.number("revision") { record.event.metadata["stepCount"] = MonitorTime.integer(steps) }
            return
        }
        let label: String
        if feed.kind == .workbuddy {
            label = feed.file.path.contains("/.workbuddy-ai/") ? "WorkBuddy AI" : "WorkBuddy"
        } else if record.event.agent == "qoderwork" { label = "QoderWork" }
        else { label = feed.file.path.contains("QwenWorkCN") ? "千问办公" : "QwenWork" }
        DesktopSource.label(&record.event,host:label)
        record.event.metadata["desktopIndex"] = "true"
        record.event.metadata.put("desktop_session_id",row.string("chatID"))
        record.event.metadata.put("desktopSubID",row.string("subID"))
        if state == "deleted" || state == "archived" || (row.number("removed") ?? 0) != 0 || (row.number("archived") ?? 0) != 0 ||
            !row.string("removed","archived").isEmpty {
            record.event.phase = .ended
        } else if ["working","running","active","in_progress"].contains(state) { record.event.phase = .working }
        else if ["pending","waiting","awaiting_input","blocked"].contains(state) { record.event.phase = .waiting }
        else if ["done","finished","completed"].contains(state) { record.event.phase = .completed }
        else if ["error","failed"].contains(state) { record.event.phase = .failed }
        else { record.event.phase = .idle }
    }
}

/// DSH can write a compact session projection between compressed transcript flushes.
/// Only metadata for a known session is accepted. Fields from other sessions are ignored.
struct DSHProjection {
    let stamp: FileStamp
    let fields: [String:String]
    let model: String
    let title: String
    let cwd: String

    static func location(for log: URL, id: String) -> URL? {
        let parent = log.deletingLastPathComponent()
        guard parent.lastPathComponent == id || parent.lastPathComponent == "session-" + id,
              id.matches(#"^[a-zA-Z0-9_-]{1,140}$"#) else { return nil }
        let sessions = parent.deletingLastPathComponent().deletingLastPathComponent()
        guard sessions.lastPathComponent == "sessions" else { return nil }
        return sessions.deletingLastPathComponent().appendingPathComponent("storages/session_projcache/sessions")
            .appendingPathComponent(id + ".json")
    }

    init?(file: URL, stamp: FileStamp) {
        guard let data = LocalFile.read(file,limit:1_048_576), let document = MonitorJSON.object(data) else { return nil }
        let record = document.object("record")
        let rows = record.object("rows")
        let identity = record.object("identity")
        guard !rows.isEmpty else { return nil }
        func val(_ key: String) -> Object { rows.object(key).object("val") }
        var metadata: [String:String] = [:]
        let usage = val("tokenUsage").object("totals")
        if let input = usage.number("uncachedInputTokens","inputTokens") {
            let cached = (usage.number("cacheReadTokens") ?? 0) + (usage.number("cacheWriteTokens") ?? 0)
            metadata["inputTokens"] = MonitorTime.integer(input + cached)
        }
        if let output = usage.number("outputTokens") { metadata["outputTokens"] = MonitorTime.integer(output) }
        let context = val("contextPressure")
        if let window = context.number("contextWindow"), window > 0,
           let tokens = context.number("pressureTokens","sampledSurfaceTokens","surfaceTokens"), tokens >= 0 {
            metadata["contextPercent"] = MonitorTime.integer(min(100,tokens * 100 / window))
            metadata["contextWindow"] = MonitorTime.integer(window)
            metadata["contextTokens"] = MonitorTime.integer(tokens)
        }
        let goal = val("goal").object("current")
        if !goal.isEmpty {
            var progress = GoalProgress()
            progress.consume(goal,at:stamp.modified)
            progress.annotate(&metadata)
        }
        let todoRows = rows.object("todos")
        let items = todoRows["val"] as? [Object] ?? todoRows.object("val").objects("items")
        if !items.isEmpty {
            var temporary = SessionRecord(agent:"dsh",id:"projection")
            temporary.tasks(items)
            metadata["tasks"] = temporary.event.metadata["tasks"]
        }
        let selection = val("modelSelection").object("lastUsed")
        metadata.put("effort",selection.string("reasoningEffort"))
        self.model = selection.string("model")
        self.stamp = stamp
        self.fields = metadata
        self.title = MonitorText.clean(rows.object("title").string("val"),max:240)
        self.cwd = identity.string("cwd")
    }

    func apply(to event: inout IslandEvent) {
        guard event.cwd.isEmpty || cwd.isEmpty || event.cwd == cwd else { return }
        if !model.isEmpty { event.model = model }
        if !title.isEmpty { event.title = title }
        if event.cwd.isEmpty { event.cwd = cwd }
        event.metadata.merge(fields) { _, new in new }
    }
}
