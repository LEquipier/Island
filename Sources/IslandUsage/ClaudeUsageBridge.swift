import Foundation
import Darwin

struct ClaudeUsageBridge {
    enum Status { case ready, connected, changed, unsupported, helperMissing }
    struct Backup: Codable {
        var previous: Data?
        var installed: String
        var createdFile: Bool
    }

    private let config: URL
    private let root: URL
    private let helper: URL
    private let archive = "claude-bridge.json"
    private let fm = FileManager.default

    init(home: URL, root: URL, helper: URL? = nil) {
        if home == FileManager.default.homeDirectoryForCurrentUser,
           let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], dir.hasPrefix("/") {
            self.config = URL(fileURLWithPath: dir).appendingPathComponent("settings.json")
        } else {
            self.config = home.appendingPathComponent(".claude/settings.json")
        }
        self.root = root
        self.helper = helper ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/island")
    }

    private func load() throws -> (object: [String: Any], bytes: Data?) {
        if !fm.fileExists(atPath: config.path) { return ([:], nil) }
        let info = try fm.attributesOfItem(atPath: config.path)
        guard info[.type] as? FileAttributeType == .typeRegular, (info[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (info[.size] as? NSNumber)?.intValue ?? Int.max <= 4_194_304 else { throw UsageFailure.invalid }
        let bytes = try Data(contentsOf: config)
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw UsageFailure.invalid }
        return (object, bytes)
    }

    private func save(_ object: [String: Any], expecting previous: Data?) throws {
        let current = try load()
        guard previous == current.bytes else { throw UsageFailure.invalid }
        let attrs = try? fm.attributesOfItem(atPath: config.path)
        let mode = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try fm.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = config.deletingLastPathComponent().appendingPathComponent(".island-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temporary) }
        guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: mode]) else { throw UsageFailure.invalid }
        if previous == nil {
            try fm.moveItem(at: temporary, to: config)
        } else {
            guard try load().bytes == previous else { throw UsageFailure.invalid }
            guard rename(temporary.path, config.path) == 0 else { throw UsageFailure.invalid }
        }
    }

    var status: Status {
        guard let snapshot = try? load() else { return .unsupported }
        let old = snapshot.object["statusLine"] as? [String: Any]
        if let backup = UsageFiles(root).load(Backup.self, archive) {
            if let command = old?["command"] as? String, command == backup.installed { return .connected }
            return .changed
        }
        if snapshot.object["statusLine"] != nil && (old?["command"] as? String == nil || old?["type"] as? String != "command") {
            return .unsupported
        }
        return fm.isExecutableFile(atPath: helper.path) ? .ready : .helperMissing
    }

    static func quote(_ input: String) -> String { "'" + input.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }

    func install() throws {
        if status == .connected { return }
        guard status == .ready else { throw UsageFailure.invalid }
        var snapshot = try load()
        let old = snapshot.object["statusLine"] as? [String: Any]
        let previous = try old.map { try JSONSerialization.data(withJSONObject: $0) }
        var line = old ?? [:]
        let original = (old?["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        // The existing command still runs under Claude's own shell. Island never executes it.
        let bridge = "ISLAND_HOME=\(Self.quote(root.path)) \(Self.quote(helper.path)) usage claude-statusline >/dev/null 2>&1 || :"
        let command: String
        if let original, !original.isEmpty {
            guard !original.contains(" usage claude-statusline") else { throw UsageFailure.invalid }
            command = """
            __island_input="$(cat)"
            printf '%s\\n' "$__island_input" | \(bridge)
            printf '%s\\n' "$__island_input" | (
            \(original)
            )
            """
        } else { command = bridge }
        line["type"] = "command"
        line["command"] = command
        snapshot.object["statusLine"] = line
        let files = UsageFiles(root)
        try files.prepare()
        try files.write(Backup(previous: previous, installed: command, createdFile: snapshot.bytes == nil), archive)
        do { try save(snapshot.object, expecting: snapshot.bytes) }
        catch {
            try? fm.removeItem(at: files.directory.appendingPathComponent(archive))
            throw error
        }
    }

    func remove() throws {
        let files = UsageFiles(root)
        guard let backup = files.load(Backup.self, archive) else { return }
        var snapshot = try load()
        guard let line = snapshot.object["statusLine"] as? [String: Any], line["command"] as? String == backup.installed else {
            throw UsageFailure.invalid
        }
        var restored = line
        if let previous = backup.previous, let old = try JSONSerialization.jsonObject(with: previous) as? [String: Any] {
            restored["command"] = old["command"]
            snapshot.object["statusLine"] = restored
        } else {
            restored.removeValue(forKey: "command")
            restored.removeValue(forKey: "type")
            guard restored.isEmpty else { throw UsageFailure.invalid }
            snapshot.object.removeValue(forKey: "statusLine")
        }
        if backup.createdFile && snapshot.object.isEmpty {
            guard try load().bytes == snapshot.bytes else { throw UsageFailure.invalid }
            try fm.removeItem(at: config)
        } else { try save(snapshot.object, expecting: snapshot.bytes) }
        try fm.removeItem(at: files.directory.appendingPathComponent(archive))
    }
}
