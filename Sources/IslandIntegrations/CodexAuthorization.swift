import Darwin
import Foundation
import IslandCore

/// A snapshot for the explicit "Review and trust" sheet. The commands and
/// trust identifiers come from Codex, never from an agent event.
public struct CodexHookReview: Sendable, Equatable {
    public struct Item: Sendable, Equatable, Identifiable {
        public let id: String
        public let event: String
        public let command: String
        public let trusted: Bool
        let currentHash: String
    }
    public let id: String
    public let file: URL
    public let items: [Item]
    public var pending: [Item] { items.filter { !$0.trusted } }
}

/// Lifecycle confined to a single review operation on a background thread.
/// Uses only the public app-server methods initialize, hooks/list and
/// config/batchWrite. Never starts an agent turn or requests auth credentials.
private final class CodexConnection {
    let task = Process()
    let input = Pipe()
    let output = Pipe()
    var buffer = Data()
    var sequence = 0

    init(paths: IntegrationPaths, directory: URL, override: URL?) throws {
        let defaultHome = FileManager.default.homeDirectoryForCurrentUser
        var options: [URL] = []
        if paths.home.path == defaultHome.path {
            options = [paths.home.appendingPathComponent(".local/bin/codex"),
                       URL(fileURLWithPath:"/opt/homebrew/bin/codex"), URL(fileURLWithPath:"/usr/local/bin/codex"),
                       URL(fileURLWithPath:"/Applications/Codex.app/Contents/Resources/codex")]
        } else if let override { options = [override] }
        guard let executable = options.first(where: { FileManager.default.isExecutableFile(atPath:$0.path) }) else {
            throw IntegrationError.invalid(IslandText.t("未找到 Codex CLI，请在 Codex 的 /hooks 中手动信任。","Codex CLI missing. Review the hooks manually in Codex /hooks."))
        }
        let temporary = paths.root.appendingPathComponent("tmp")
        try IntegrationFiles.ownedDirectory(temporary,requirePrivate:true)
        try IntegrationFiles.ownedDirectory(directory,create:false)
        let config = directory.appendingPathComponent("config.toml")
        var info = stat()
        if lstat(config.path,&info) == 0 {
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0 else {
                throw IntegrationError.unsafePath(config.path)
            }
        } else if errno != ENOENT { throw IntegrationError.io(config.path,errno) }
        var env = LocalProgram.environment(paths)
        env["CODEX_HOME"] = directory.path
        task.executableURL = executable
        task.arguments = ["app-server","--listen","stdio://","-c","check_for_update_on_startup=false"]
        task.currentDirectoryURL = temporary
        task.environment = env
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1)
        try task.run()
        do {
            _ = try request("initialize", [
                "clientInfo":["name":"island","title":"Island","version":"1.0"],
                "capabilities":["experimentalApi":true]
            ])
            try write(["method":"initialized"])
        } catch {
            finish()
            throw error
        }
    }

    deinit { finish() }

    func finish() {
        try? input.fileHandleForWriting.close()
        if task.isRunning { task.terminate() }
    }

    private func write(_ value: HookJSON) throws {
        var frame = try IntegrationFiles.json(value)
        guard frame.count < 32768 else { throw IntegrationError.tooLarge }
        frame.append(10)
        try input.fileHandleForWriting.write(contentsOf:frame)
    }

    func request(_ method: String, _ params: HookJSON) throws -> HookJSON {
        sequence += 1
        try write(["id":sequence,"method":method,"params":params])
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        let fd = output.fileHandleForReading.fileDescriptor
        var bytes = [UInt8](repeating:0,count:16384)
        while ProcessInfo.processInfo.systemUptime < deadline {
            while let end = buffer.firstIndex(of:10) {
                let message = buffer[..<end]
                buffer.removeSubrange(...end)
                guard let response = try? JSONSerialization.jsonObject(with:message) as? HookJSON,
                      response["id"] as? Int == sequence else { continue }
                guard let result = response["result"] as? HookJSON else { throw IntegrationError.invalid("Codex " + method) }
                return result
            }
            var info = pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            let status = poll(&info,1,250)
            if status == 0 || (status < 0 && errno == EINTR) { continue }
            guard status > 0 && info.revents & Int16(POLLIN) != 0 else { throw IntegrationError.unavailable }
            let length = read(fd,&bytes,bytes.count)
            guard length > 0 else { throw IntegrationError.unavailable }
            guard length + buffer.count <= 8 << 20 else { throw IntegrationError.tooLarge }
            buffer.append(bytes,count:length)
        }
        throw IntegrationError.timedOut
    }
}

struct CodexAuthorization {
    let paths: IntegrationPaths
    let definition: HookDefinition
    let override: URL?
    private var config: URL { definition.url(paths.home) }

    private func listing(_ server: CodexConnection, owned: [String:Data]) throws -> CodexHookReview {
        let directory = paths.root.appendingPathComponent("tmp")
        let response = try server.request("hooks/list",["cwds":[directory.path]])
        let canonical = config.resolvingSymlinksInPath().path
        let entries = ((response["data"] as? [HookJSON])?.first?["hooks"] as? [HookJSON]) ?? []
        var matches: [CodexHookReview.Item] = []
        for hook in entries {
            guard hook.text("source") == "user", hook.text("handlerType") == "command",
                  !hook.boolean("isManaged"), !hook.boolean("async"), hook.boolean("enabled"),
                  URL(fileURLWithPath:hook.text("sourcePath")).resolvingSymlinksInPath().path == canonical,
                  let event = owned.keys.first(where: { $0.lowercased() == hook.text("eventName").lowercased() }),
                  let bytes = owned[event],
                  let handler = try? JSONSerialization.jsonObject(with:bytes) as? HookJSON,
                  hook.text("command") == handler.text("command"),
                  handler.text("command") == definition.command(paths,event:event,observeOnly:handler.text("command").hasSuffix(" --observe-only")),
                  ["untrusted","trusted","modified"].contains(hook.text("trustStatus")) else { continue }
            let key = hook.text("key"), hash = hook.text("currentHash")
            guard (key.hasPrefix(canonical + ":") || key.hasPrefix(hook.text("sourcePath") + ":")), key.count < 4096, !key.contains("\""), !key.contains("\\"),
                  HookText.clean(key,max:4096) == key, !hash.isEmpty, hash.count < 512,
                  !matches.contains(where: { $0.event == event || $0.id == key }) else {
                throw IntegrationError.invalid("Codex hook identity")
            }
            matches.append(CodexHookReview.Item(id:key,event:event,command:handler.text("command"),
                                               trusted:hook.text("trustStatus") == "trusted",currentHash:hash))
        }
        guard !matches.isEmpty else {
            throw IntegrationError.invalid(IslandText.t("Codex 未列出匹配的 Hook，请在 /hooks 中查看。","No matching hooks in Codex. Review /hooks."))
        }
        return CodexHookReview(id:definition.id,file:config,items:matches.sorted { $0.id < $1.id })
    }

    private func session(_ state: HookState) throws -> (CodexConnection,[String:Data]) {
        guard definition.agent == "codex", let installation = state.installs[definition.id],
              let file = installation.files.first(where: { $0.url.path == config.path }),
              let helper = try IntegrationFiles.read(paths.helper,limit:160 << 20),
              IntegrationFiles.fingerprint(helper) == state.helperDigest,
              let data = try IntegrationFiles.read(config,limit:4 << 20)
        else { throw IntegrationError.changed(config.path) }
        let document = try HookConfiguration(definition,data:data)
        guard document.missing(file.handlers).isEmpty else { throw IntegrationError.changed(config.path) }
        let server = try CodexConnection(paths:paths,directory:definition.folderURL(paths.home),override:override)
        return (server,file.handlers)
    }

    func review(_ state: HookState) throws -> CodexHookReview {
        let (server,owned) = try session(state)
        return try listing(server,owned:owned)
    }

    /// The UI has shown all commands and the user has confirmed them. Re-read
    /// official metadata to reject intervening edits, renamed or replaced hooks.
    func authorize(_ snapshot: CodexHookReview, state: HookState) throws -> [String:String] {
        let (server,owned) = try session(state)
        let current = try listing(server,owned:owned)
        guard current == snapshot else { throw IntegrationError.changed(config.path) }
        let edits = snapshot.pending.map { item in
            ["keyPath":"hooks.state.\"\(item.id)\".trusted_hash","mergeStrategy":"replace","value":item.currentHash]
        }
        guard !edits.isEmpty else { return [:] }
        _ = try server.request("config/batchWrite",["edits":edits,"reloadUserConfig":true])
        let checked = try listing(server,owned:owned)
        guard checked.pending.isEmpty, checked.items.map(\.id) == current.items.map(\.id) else {
            throw IntegrationError.invalid("Codex /hooks")
        }
        return Dictionary(uniqueKeysWithValues:snapshot.pending.map { ($0.id,$0.currentHash) })
    }

    func revoke(_ state: HookState, trusted: [String:String]) throws {
        guard !trusted.isEmpty else { return }
        let (server,owned) = try session(state)
        let current = try listing(server,owned:owned)
        let edits = current.items.filter { $0.trusted && trusted[$0.id] == $0.currentHash }.map { item -> HookJSON in
            ["keyPath":"hooks.state.\"\(item.id)\".trusted_hash","mergeStrategy":"replace","value":NSNull()]
        }
        if !edits.isEmpty { _ = try server.request("config/batchWrite",["edits":edits,"reloadUserConfig":true]) }
    }
}
