import CryptoKit
import Foundation
import IslandCore

struct RegisteredRoot: Codable, Equatable, Sendable {
    let id: String
    let base: String
    let directory: URL
}

struct HookState: Codable, Sendable {
    var automatic = false
    var disabled: Set<String> = []
    var custom: [RegisteredRoot] = []
    var installs: [String: HookInstallation] = [:]
    var helperDigest: String?
    var definitions: [HookDefinition] {
        HookCatalog.all + custom.compactMap { record in
            guard HookCatalog.forkable.contains(record.base), record.directory.isFileURL,
                  let definition = HookCatalog.all.first(where: { $0.id == record.base }) else { return nil }
            return definition.fork(record.directory, id: record.id)
        }
    }
}

struct HookInstallation: Codable, Sendable {
    var observeOnly: Bool
    var files: [OwnedHookFile]
    var events: [String]
    var codexTrust: [String:String]?
    var pluginActivated: Bool?
    var dshProfile: String? = nil
}

struct OwnedHookFile: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case json, block, plugin, registeredEditor }
    var kind: Kind
    var url: URL
    var installedHash: String
    var originalHash: String?
    var originalMode: UInt16
    var backup: String?
    var handlers: [String:Data] = [:]
    var block: Data?
}

struct HookChange {
    var url: URL
    var before: Data?
    var after: Data?
    var beforeMode: mode_t
    var afterMode: mode_t
    private var sideEffect: ((Bool) throws -> Void)?

    init(_ url: URL, _ before: Data?, _ after: Data?, mode: mode_t? = nil) {
        self.url = url
        self.before = before
        self.after = after
        var info = stat()
        let old = lstat(url.path, &info) == 0 ? info.st_mode & 0o777 : 0o600
        self.beforeMode = old
        self.afterMode = mode ?? old
    }

    init(_ url: URL, action: @escaping (Bool) throws -> Void) {
        self.init(url,nil,nil)
        sideEffect = action
    }

    func apply(reversed: Bool = false) throws {
        if let sideEffect { try sideEffect(reversed); return }
        let source = reversed ? after : before
        let target = reversed ? before : after
        let mode = reversed ? beforeMode : afterMode
        guard source != target || beforeMode != afterMode else { return }
        if let target { try IntegrationFiles.write(target, to: url, replacing: source, mode:mode) }
        else if let source { try IntegrationFiles.delete(url, matching:source) }
    }

    static func commit(_ changes: [HookChange]) throws {
        var completed = [HookChange]()
        do {
            for change in changes {
                try change.apply()
                completed.append(change)
            }
        } catch {
            for change in completed.reversed() { try? change.apply(reversed:true) }
            throw error
        }
    }
}

extension IntegrationFiles {
    static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

extension HookDefinition {
    func command(_ paths: IntegrationPaths, event: String, observeOnly: Bool) -> String {
        let observer = observeOnly ? " --observe-only" : ""
        return IntegrationFiles.quote(paths.helper.path) + " --source " + agent + " --event " + event + observer
    }

    func blocking(_ event: String, observeOnly: Bool) -> Bool {
        !observeOnly && canApprove &&
            (event.lowercased() == "permissionrequest" || agent == "claude" && ["PreToolUse","Elicitation"].contains(event))
    }

    func handler(paths: IntegrationPaths, event: String, observeOnly: Bool) -> HookJSON {
        let request = blocking(event,observeOnly:observeOnly)
        let command = command(paths,event:event,observeOnly:observeOnly)
        let timeout = request ? 7200 : 5
        switch format {
        case .cursor:
            return ["command":command]
        case .copilot:
            return ["type":"command","bash":command,"timeoutSec":timeout]
        case .zcode:
            return ["type":"process","command":paths.helper.path,
                    "args":["--source",agent,"--event",event] + (observeOnly ? ["--observe-only"] : []),
                    "enabled":true,"timeoutMs":timeout * 1000]
        default:
            return ["type":"command","command":command, "timeout":agent == "gemini" ? 5000 : timeout]
        }
    }
}

/// Own individual command objects, not entire hooks arrays. If another tool
/// adds a handler to our matcher group, preserve it when removing ours.
struct HookConfiguration {
    let definition: HookDefinition
    private var document: HookJSON
    private(set) var rules: HookJSON
    private var direct: Bool { [.copilot,.cursor].contains(definition.format) }

    init(_ definition: HookDefinition, data: Data?) throws {
        self.definition = definition
        let root: HookJSON
        if let data {
            guard !data.isEmpty, let decoded = try? JSONSerialization.jsonObject(with: data) as? HookJSON
            else { throw IntegrationError.invalid(definition.file) }
            root = decoded
        } else { root = [:] }
        document = root
        if definition.format == .droid { rules = root }
        else {
            if root["hooks"] != nil && !(root["hooks"] is HookJSON) { throw IntegrationError.invalid("hooks") }
            let hooks = root["hooks"] as? HookJSON ?? [:]
            if definition.format == .zcode {
                if hooks["events"] != nil && !(hooks["events"] is HookJSON) { throw IntegrationError.invalid("hooks.events") }
                rules = hooks["events"] as? HookJSON ?? [:]
            } else { rules = hooks }
        }
        if direct, let version = root["version"], (version as? Int) != 1 {
            throw IntegrationError.invalid("version")
        }
        for event in definition.events where rules[event] != nil {
            guard let groups = rules[event] as? [HookJSON] else { throw IntegrationError.invalid("hooks.\(event)") }
            if !direct && !groups.allSatisfy({ $0["hooks"] is [HookJSON] }) { throw IntegrationError.invalid("hooks.\(event).hooks") }
        }
    }

    var disabled: Bool {
        if document.boolean("disableAllHooks") { return true }
        let config = document.dict("hooks")
        return definition.format == .zcode && config["enabled"] != nil && !config.boolean("enabled")
    }

    func handlers(_ event: String) -> [HookJSON] {
        let entries = rules[event] as? [HookJSON] ?? []
        if direct { return entries }
        return entries.flatMap { $0["hooks"] as? [HookJSON] ?? [] }
    }

    func hasScript(_ event: String) -> Bool {
        handlers(event).contains { item in
            let cmd = item.text("command","bash") + " " + ((item["args"] as? [String]) ?? []).joined(separator:" ")
            return ["ISLAND_CUSTOM_HOOK=1", "--island-custom"].contains(where: cmd.contains)
        }
    }

    func hasConflict(excluding entries: [String:Data] = [:]) -> Bool {
        guard definition.canApprove else { return false }
        for event in definition.events where definition.blocking(event,observeOnly:false) {
            if hasScript(event) { continue }
            if handlers(event).contains(where: { handler in
                if handler.boolean("async") || handler["enabled"] as? Bool == false { return false }
                if let own = entries[event], (try? IntegrationFiles.json(handler)) == own { return false }
                return true
            }) { return true }
        }
        return false
    }

    func missing(_ entries: [String:Data]) -> [String] {
        entries.compactMap { key, bytes in
            if hasScript(key) || handlers(key).contains(where: { (try? IntegrationFiles.json($0)) == bytes }) { return nil }
            return key
        }.sorted()
    }

    mutating func remove(_ entries: [String:Data]) throws {
        for (event, bytes) in entries {
            guard let groups = rules[event] as? [HookJSON] else { continue }
            var retained: [HookJSON] = []
            var removed = false
            for var group in groups {
                if direct {
                    if !removed && (try? IntegrationFiles.json(group)) == bytes { removed = true; continue }
                } else if var handlers = group["hooks"] as? [HookJSON],
                          !removed, let index = handlers.firstIndex(where: { (try? IntegrationFiles.json($0)) == bytes }) {
                    handlers.remove(at:index)
                    removed = true
                    if handlers.isEmpty { continue }
                    group["hooks"] = handlers
                }
                retained.append(group)
            }
            if removed { rules[event] = retained.isEmpty ? nil : retained }
        }
    }

    mutating func insert(paths: IntegrationPaths, observeOnly: Bool) throws -> [String:Data] {
        guard !disabled else { throw IntegrationError.invalid(IslandText.t("已在 Agent 中禁用 Hook", "Hooks disabled by host")) }
        guard observeOnly || !hasConflict() else { throw IntegrationError.conflict(definition.name) }
        var handlers = [String:Data]()
        for event in definition.events {
            if hasScript(event) { continue }
            let handler = definition.handler(paths:paths,event:event,observeOnly:observeOnly)
            let bytes = try IntegrationFiles.json(handler)
            guard !self.handlers(event).contains(where: { (try? IntegrationFiles.json($0)) == bytes }) else { continue }
            var list = rules[event] as? [HookJSON] ?? []
            if direct {
                list.append(handler)
            } else {
                var group: HookJSON = ["hooks":[handler]]
                if event == "PreCompact" || event == "PostCompact" { group["matcher"] = "manual|auto" }
                list.append(group)
            }
            rules[event] = list
            handlers[event] = bytes
        }
        return handlers
    }

    func encoded() throws -> Data {
        var output = document
        switch definition.format {
        case .droid: output = rules
        case .zcode:
            var hooks = document.dict("hooks")
            if hooks["enabled"] == nil { hooks["enabled"] = true }
            hooks["events"] = rules
            output["hooks"] = hooks
        default:
            if direct { output["version"] = 1 }
            output["hooks"] = rules
        }
        var data = try IntegrationFiles.json(output, pretty:true)
        data.append(10)
        return data
    }
}

enum HookBlock {
    static func toml(_ definition: HookDefinition, paths: IntegrationPaths) -> String {
        var lines = [String]()
        let marker = "# island:\(definition.agent)"
        lines.append(marker + " begin")
        for event in definition.events {
            let command = definition.command(paths, event:event, observeOnly:true)
            let quoted = String(IntegrationFiles.text([command]).dropFirst().dropLast())
            if definition.format == .deepseek { lines.append("[[hooks.hooks]]") }
            else { lines.append("[[hooks]]") }
            if definition.format == .mistral {
                lines += ["name = \"island-\(event)\"", "type = \"\(event)\""]
            } else { lines.append("event = \"\(event)\"") }
            lines.append("command = \(quoted)")
            if definition.format != .deepseek { lines.append("timeout = 5") }
            lines.append("")
        }
        lines.append(marker + " end")
        return lines.joined(separator:"\n") + "\n"
    }

    static func remove(_ block: Data, from current: Data, url: URL) throws -> Data {
        guard let range = current.range(of:block) else { throw IntegrationError.changed(url.path) }
        var remaining = current
        remaining.removeSubrange(range)
        return remaining
    }
}
