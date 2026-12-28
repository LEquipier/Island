import Darwin
import Foundation
import IslandCore

/// An explicit opt-in per integration. Every edit is made from a fresh read
/// under an advisory lock, with private backups and compare-before-replace.
public final class HookManager: @unchecked Sendable {
    private let paths: IntegrationPaths
    private let sourceURL: URL?
    private let editorCLI: URL?
    private let codexCLI: URL?
    private let maxConfig = 4 << 20
    private let maxBinary = 160 << 20
    private let fm = FileManager.default

    public var root: URL { paths.root }
    public var home: URL { paths.home }
    public var helperURL: URL { paths.helper }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, helperURL: URL? = nil, root: URL? = nil, editorCLI: URL? = nil, codexCLI: URL? = nil) {
        self.codexCLI = codexCLI
        self.editorCLI = editorCLI
        paths = IntegrationPaths(home:home, root:root)
        sourceURL = helperURL ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/island")
    }

    private func load() throws -> (HookState,Data?) {
        guard let data = try IntegrationFiles.read(paths.registry,limit:maxConfig) else { return (HookState(), nil) }
        guard let state = try? JSONDecoder().decode(HookState.self,from:data) else { throw IntegrationError.invalid(paths.registry.path) }
        return (state,data)
    }

    private func update(_ operation: (inout HookState, inout [HookChange]) throws -> Void) throws {
        try IntegrationFiles.ownedDirectory(paths.root)
        let directory = paths.registry.deletingLastPathComponent()
        try IntegrationFiles.ownedDirectory(directory,requirePrivate:true)
        let fd = try IntegrationFiles.lock(directory.appendingPathComponent("mutation.lock"))
        defer { close(fd) }
        var (state, prior) = try load()
        var changes = [HookChange]()
        try operation(&state, &changes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let saved = try encoder.encode(state)
        guard saved.count <= maxConfig else { throw IntegrationError.tooLarge }
        changes.append(HookChange(paths.registry,prior,saved,mode:0o600))
        try HookChange.commit(changes)
    }

    private func helper(_ state: inout HookState, _ changes: inout [HookChange]) throws {
        guard let sourceURL, fm.isExecutableFile(atPath:sourceURL.path) else {
            if fm.isExecutableFile(atPath:paths.helper.path), let previous = try IntegrationFiles.read(paths.helper,limit:maxBinary),
               state.helperDigest == IntegrationFiles.fingerprint(previous) { return }
            throw IntegrationError.invalid("Contents/Helpers/island")
        }
        var metadata = stat()
        guard lstat(sourceURL.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size < maxBinary, metadata.st_mode & 0o002 == 0
        else { throw IntegrationError.unsafePath(sourceURL.path) }
        let previous = try IntegrationFiles.read(paths.helper,limit:maxBinary)
        let next = try Data(contentsOf:sourceURL)
        if let previous, previous != next, state.helperDigest != IntegrationFiles.fingerprint(previous) {
            throw IntegrationError.changed(paths.helper.path)
        }
        state.helperDigest = IntegrationFiles.fingerprint(next)
        if previous != next || !fm.isExecutableFile(atPath:paths.helper.path) {
            changes.append(HookChange(paths.helper,previous,next,mode:0o700))
        }
    }

    /// Publishing the helper alone never writes to an agent configuration.
    public func prepareHelper() throws {
        try update { state, changes in try helper(&state,&changes) }
    }

    public func reviewCodexHooks(_ id: String) throws -> CodexHookReview {
        let (state,_) = try load()
        guard let definition = state.definitions.first(where: { $0.id == id && $0.agent == "codex" }) else { throw IntegrationError.invalid(id) }
        return try CodexAuthorization(paths:paths,definition:definition,override:codexCLI).review(state)
    }

    /// Call after the user reviews the exact commands in a CodexHookReview.
    public func authorizeCodexHooks(_ snapshot: CodexHookReview) throws {
        try update { state, _ in
            let id = snapshot.id
            guard let definition = state.definitions.first(where: { $0.id == id && $0.agent == "codex" }) else { throw IntegrationError.invalid(id) }
            let authority = CodexAuthorization(paths:paths,definition:definition,override:codexCLI)
            let newlyTrusted = try authority.authorize(snapshot,state:state)
            let prior = state.installs[id]?.codexTrust ?? [:]
            state.installs[id]?.codexTrust = prior.merging(newlyTrusted) { _, current in current }
        }
    }

    /// Explicit secondary action after the user confirms the host change.
    /// Installing files, automatic setup and listing all leave host services alone.
    public func performPluginAction(_ action: HostPluginAction, id: String) throws {
        try update { state, changes in
            guard let definition = state.definitions.first(where: { $0.id == id }),
                  ["hermes","openclaw"].contains(definition.agent), let installation = state.installs[id]
            else { throw IntegrationError.invalid(id) }
            let control = HostPluginControl(definition:definition,paths:paths)
            guard control.executable != nil else { throw IntegrationError.invalid(definition.name + " CLI") }
            for item in installation.files {
                try checkPath(item.url,definition:definition)
                guard let data = try IntegrationFiles.read(item.url), IntegrationFiles.fingerprint(data) == item.installedHash
                else { throw IntegrationError.changed(item.url.path) }
            }
            changes.append(HookChange(definition.url(paths.home)) { rollback in
                if !rollback { try control.execute(action) }
            })
            if action != .restartGateway { state.installs[id]?.pluginActivated = action == .enable }
        }
    }

    public func statuses() -> [HookStatus] {
        do {
            let (state,_) = try load()
            return state.definitions.map { status($0, state:state) }
        } catch {
            return HookCatalog.all.map { status($0,state:HookState(),disabledReason:error.localizedDescription) }
        }
    }

    public var automatic: Bool { (try? load().0.automatic) ?? false }

    public func setAutomatic(_ enabled: Bool) throws {
        try update { state, _ in state.automatic = enabled }
    }

    public func configureNewAgents() throws {
        let (state,_) = try load()
        guard state.automatic else { return }
        // Never repair deleted entries in the background. Once a host has
        // been managed or explicitly disabled it requires a manual action.
        for definition in state.definitions where !definition.isCustom &&
            definition.format != .manual && !state.disabled.contains(definition.id) &&
            state.installs[definition.id] == nil && definition.detected(paths:paths) {
            let snapshot = status(definition,state:state)
            guard !snapshot.conflict, snapshot.issues.isEmpty else { continue }
            try? install(definition.id,observeOnly:false,automatic:true)
        }
    }

    /// The host directory (e.g. ~/.other-codex), not a hook file path.
    @discardableResult public func addConfiguration(_ agent: String, directory: URL) throws -> String {
        guard HookCatalog.forkable.contains(agent), directory.isFileURL else { throw IntegrationError.invalid(agent) }
        let folder = directory.standardizedFileURL
        try IntegrationFiles.ownedDirectory(folder,create:false)
        let id = agent + "-" + UUID().uuidString.lowercased()
        try update { state, _ in
            let real = folder.resolvingSymlinksInPath().path
            guard !state.definitions.contains(where: {
                $0.agent == agent && $0.folderURL(paths.home).resolvingSymlinksInPath().path == real
            }) else { throw IntegrationError.invalid(IslandText.t("该路径已配置","Directory already configured")) }
            state.custom.append(RegisteredRoot(id:id,base:agent,directory:folder))
        }
        return id
    }

    public func forgetConfiguration(_ id: String) throws {
        try update { state, changes in
            guard let definition = state.definitions.first(where: { $0.id == id && $0.isCustom }) else { throw IntegrationError.invalid(id) }
            try uninstall(definition,state:&state,changes:&changes)
            state.custom.removeAll { $0.id == id }
            state.disabled.remove(id)
        }
    }

    public func install(_ id: String, observeOnly: Bool = false) throws {
        try install(id,observeOnly:observeOnly,automatic:false)
    }

    /// Migrate a single active DSH profile without touching other installations.
    public func installDSH(profile: String) throws {
        try install("dsh",observeOnly:true,automatic:false,dshProfile:profile)
    }

    private func install(_ id: String, observeOnly: Bool, automatic: Bool, dshProfile: String? = nil) throws {
        try update { state, changes in
            guard let definition = state.definitions.first(where: { $0.id == id }), definition.format != .manual
            else { throw IntegrationError.invalid(id) }
            if automatic && (!state.automatic || state.disabled.contains(id) || state.installs[id] != nil) { return }
            let observer = observeOnly || !definition.canApprove
            try helper(&state,&changes)
            let previous = state.installs[id]
            if let dshProfile, let previous, dshProfile != previous.dshProfile {
                throw IntegrationError.invalid("Remove the previous DSH integration before switching profiles")
            }
            let selectedProfile = dshProfile ?? previous?.dshProfile
            let config = definition.url(paths.home)
            let editor = EditorInstaller(editor:definition,paths:paths,injectedCLI:editorCLI)
            let installed: [OwnedHookFile]
            let events: [String]
            if definition.format.jsonFile {
                try checkPath(config,definition:definition)
                let current = try IntegrationFiles.read(config,limit:maxConfig)
                let old = previous?.files.first(where: { $0.url.path == config.path })
                var contents = try HookConfiguration(definition,data:current)
                try contents.remove(old?.handlers ?? [:])
                if !observer && hasExternalConflict(definition) { throw IntegrationError.conflict(definition.name) }
                let handlers = try contents.insert(paths:paths,observeOnly:observer)
                let output = try contents.encoded()
                guard !handlers.isEmpty else { throw IntegrationError.invalid(IslandText.t("已有脚本接管此 Agent","Hooks already managed by a script")) }
                var record = try planWrite(.json,url:config,old:old,current:current,next:output,changes:&changes)
                record.handlers = handlers
                installed = [record]
                events = handlers.keys.sorted()
            } else if definition.format.tomlFile {
                try checkPath(config,definition:definition)
                let current = try IntegrationFiles.read(config,limit:maxConfig)
                let old = previous?.files.first(where: { $0.url.path == config.path })
                let block = HookBlock.toml(definition,paths:paths)
                installed = [try appendBlock(block,url:config,current:current,old:old,changes:&changes)]
                events = definition.events
            } else if definition.format == .editor && editor.useCLI {
                let outputs = try PluginFiles.render(definition,paths:paths,observeOnly:true)
                for output in outputs { try checkPath(output.url,definition:definition) }
                let (change, files) = try editor.installChange(outputs,existing:previous)
                installed = files
                events = definition.events
                changes.append(change)
            } else {
                let outputs = try PluginFiles.render(definition, paths:paths, observeOnly:observer,dshProfile:selectedProfile)
                guard !outputs.isEmpty else { throw IntegrationError.invalid(id) }
                var files = [OwnedHookFile]()
                for output in outputs {
                    try checkPath(output.url,definition:definition)
                    let current = try IntegrationFiles.read(output.url,limit:maxConfig)
                    let old = previous?.files.first(where: { $0.url.path == output.url.path })
                    if output.append {
                        files.append(try appendBlock(String(decoding:output.data,as:UTF8.self),url:output.url,current:current,old:old,changes:&changes))
                    } else {
                        // Never overwrite a user-supplied or edited plugin.
                        if let current, old?.installedHash != IntegrationFiles.fingerprint(current) {
                            throw IntegrationError.changed(output.url.path)
                        }
                        let entry = try planWrite(.plugin,url:output.url,old:old,current:current,next:output.data,changes:&changes)
                        files.append(entry)
                    }
                }
                installed = files
                events = definition.events
            }
            state.installs[id] = HookInstallation(observeOnly:observer,files:installed,events:events,codexTrust:previous?.codexTrust,pluginActivated:previous?.pluginActivated,dshProfile:selectedProfile)
            state.disabled.remove(id)
        }
    }

    private func appendBlock(_ snippet: String, url: URL, current: Data?, old: OwnedHookFile?,
                             changes: inout [HookChange]) throws -> OwnedHookFile {
        var baseline = current ?? Data()
        if let previous = old?.block, let current, current.range(of: previous) != nil {
            baseline = try HookBlock.remove(previous,from:current,url:url)
        }
        guard let text = String(data:baseline,encoding:.utf8), !text.contains("# island:") else {
            throw IntegrationError.changed(url.path)
        }
        if snippet.contains("[[hooks]]") && HookText.matches(text,#"(?m)^\s*hooks\s*="#) {
            throw IntegrationError.invalid("hooks")
        }
        if snippet.contains("[[hooks.hooks]]") && HookText.matches(text,#"(?m)^\s*enabled\s*=\s*false"#) {
            throw IntegrationError.invalid("hooks.enabled")
        }
        if snippet.hasPrefix("# island:dsh begin") {
            // A freshly created DSH profile may use the flow-style empty
            // sequence []. Appending a block list to it is not valid YAML.
            var lines = text.components(separatedBy:"\n")
            let relevant = lines.indices.filter { index in
                let line = lines[index].trimmingCharacters(in:.whitespacesAndNewlines)
                return !line.isEmpty && !line.hasPrefix("#") && line != "---"
            }
            if let first = relevant.first {
                let trimmed = lines[first].trimmingCharacters(in:.whitespacesAndNewlines)
                if relevant.count == 1 && HookText.matches(trimmed,#"\A\[\s*\]\s*(?:#.*)?\z"#) {
                    lines[first] = trimmed.firstIndex(of:"#").map { String(trimmed[$0...]) } ?? ""
                    baseline = Data(lines.joined(separator:"\n").utf8)
                } else {
                    guard relevant.allSatisfy({ index in
                        let line = lines[index]
                        return line.hasPrefix("- ") || line == "-" || line.hasPrefix(" ")
                    }), lines[first].hasPrefix("-") else { throw IntegrationError.invalid(url.path) }
                }
            }
        }
        let block = Data(((baseline.isEmpty || baseline.last == 10 ? "" : "\n") + snippet).utf8)
        let output = baseline + block
        var record = try planWrite(.block,url:url,old:old,current:current,next:output,changes:&changes)
        record.block = block
        return record
    }

    private func planWrite(_ kind: OwnedHookFile.Kind, url: URL, old: OwnedHookFile?, current: Data?,
                           next: Data, changes: inout [HookChange]) throws -> OwnedHookFile {
        guard next.count <= maxConfig else { throw IntegrationError.tooLarge }
        let change = HookChange(url,current,next)
        let digest = IntegrationFiles.fingerprint(next)
        let existing = current.map(IntegrationFiles.fingerprint)
        var backup: String? = old?.backup
        if let current, current != next {
            let directory = paths.root.appendingPathComponent("backups")
            try IntegrationFiles.ownedDirectory(directory,requirePrivate:true)
            let name = UUID().uuidString + ".bak"
            changes.append(HookChange(directory.appendingPathComponent(name),nil,current,mode:0o600))
            if old == nil { backup = name }
        }
        // If the user edited the live file in between, byte-for-byte restore
        // would erase their edit. In that case always remove just our entries.
        let pristine = old == nil || old?.installedHash == existing && old?.originalHash != "changed"
        changes.append(change)
        return OwnedHookFile(kind:kind,url:url,installedHash:digest,
                             originalHash:pristine ? (old != nil ? old?.originalHash : existing) : "changed",
                             originalMode:old?.originalMode ?? change.beforeMode,backup:backup)
    }

    public func repair(_ id: String) throws {
        let prior = try load().0.installs[id]
        try install(id,observeOnly:prior?.observeOnly ?? false)
    }

    public func remove(_ id: String) throws {
        try update { state, changes in
            guard let definition = state.definitions.first(where: { $0.id == id }) else { throw IntegrationError.invalid(id) }
            try uninstall(definition,state:&state,changes:&changes)
            state.disabled.insert(id)
        }
    }

    public func removeAll() throws {
        try update { state, changes in
            state.automatic = false
            for definition in state.definitions where state.installs[definition.id] != nil {
                try uninstall(definition,state:&state,changes:&changes)
                state.disabled.insert(definition.id)
            }
        }
    }

    private func uninstall(_ definition: HookDefinition, state: inout HookState, changes: inout [HookChange]) throws {
        guard let record = state.installs[definition.id] else { return }
        if record.pluginActivated == true && ["hermes","openclaw"].contains(definition.agent) {
            let control = HostPluginControl(definition:definition,paths:paths)
            if control.executable != nil {
                changes.append(HookChange(definition.url(paths.home)) { rollback in
                    if !rollback { try control.execute(.disable) }
                })
            }
        }
        if definition.agent == "codex", let trusted = record.codexTrust, !trusted.isEmpty {
            // Revoke only records this app created. A missing CLI, a manually
            // removed hook or a changed key must not prevent configuration removal.
            let service = CodexAuthorization(paths:paths,definition:definition,override:codexCLI)
            let snapshot = state
            changes.append(HookChange(definition.url(paths.home)) { rollback in
                if !rollback { try? service.revoke(snapshot,trusted:trusted) }
            })
        }
        if definition.format == .editor && record.files.allSatisfy({ $0.kind == .registeredEditor }) {
            let installer = EditorInstaller(editor:definition,paths:paths,injectedCLI:editorCLI)
            for file in record.files { try checkPath(file.url,definition:definition) }
            changes.append(try installer.removeChange(record.files))
            state.installs.removeValue(forKey:definition.id)
            return
        }
        for file in record.files {
            try checkPath(file.url,definition:definition)
            guard let data = try IntegrationFiles.read(file.url,limit:maxConfig) else { continue }
            let restored: Data?
            if file.installedHash == IntegrationFiles.fingerprint(data), file.originalHash != "changed" {
                if let hash = file.originalHash {
                    guard let name = file.backup, name == (name as NSString).lastPathComponent,
                          let backup = try IntegrationFiles.read(paths.root.appendingPathComponent("backups/" + name),limit:maxConfig),
                          IntegrationFiles.fingerprint(backup) == hash else { throw IntegrationError.changed(file.url.path) }
                    restored = backup
                } else { restored = nil }
            } else {
                switch file.kind {
                case .json:
                    var contents = try HookConfiguration(definition,data:data)
                    let old = try contents.encoded()
                    try contents.remove(file.handlers)
                    let updated = try contents.encoded()
                    if old == updated { continue }
                    restored = updated
                case .block:
                    guard let snippet = file.block else { throw IntegrationError.changed(file.url.path) }
                    restored = try HookBlock.remove(snippet,from:data,url:file.url)
                case .plugin,.registeredEditor:
                    throw IntegrationError.changed(file.url.path)
                }
            }
            changes.append(HookChange(file.url,data,restored,mode:file.originalMode))
        }
        state.installs.removeValue(forKey:definition.id)
    }

    private func checkPath(_ url: URL, definition: HookDefinition) throws {
        guard url.isFileURL, !url.path.contains("\0"), !url.path.contains("\n") else { throw IntegrationError.unsafePath(url.path) }
        let base = (definition.customRoot ?? paths.home).standardizedFileURL
        let targets = [base, paths.root.standardizedFileURL]
        let path = url.standardizedFileURL
        guard let owner = targets.first(where: { path.path.hasPrefix($0.path + "/") }) else {
            throw IntegrationError.unsafePath(url.path)
        }
        var folder = path.deletingLastPathComponent()
        while folder.path != owner.path {
            var info = stat()
            if lstat(folder.path,&info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
                    throw IntegrationError.unsafePath(folder.path)
                }
            } else if errno != ENOENT { throw IntegrationError.io(folder.path,errno) }
            guard folder.path != "/" else { throw IntegrationError.unsafePath(url.path) }
            folder.deleteLastPathComponent()
        }
    }

    private func hasExternalConflict(_ definition: HookDefinition) -> Bool {
        guard definition.agent == "copilot" else { return false }
        let own = definition.url(paths.home)
        let siblings = (try? fm.contentsOfDirectory(at:own.deletingLastPathComponent(),includingPropertiesForKeys:nil)) ?? []
        return siblings.contains { url in
            guard url.pathExtension == "json", url.path != own.path else { return false }
            guard let data = try? IntegrationFiles.read(url,limit:maxConfig),
                  let dict = try? JSONSerialization.jsonObject(with:data) as? HookJSON else { return true }
            return dict.dict("hooks").keys.contains(where: { $0.lowercased() == "permissionrequest" })
        }
    }

    private func status(_ definition: HookDefinition, state: HookState, disabledReason: String? = nil) -> HookStatus {
        let record = state.installs[definition.id]
        let detected = definition.detected(paths:paths)
        let path = definition.url(paths.home)
        var conflict = false
        var missing = [String]()
        var issues = disabledReason.map { [$0] } ?? []
        if detected || record != nil {
            do {
                if definition.format.jsonFile {
                    try checkPath(path,definition:definition)
                    let contents = try HookConfiguration(definition,data:try IntegrationFiles.read(path,limit:maxConfig))
                    let owned = record?.files.first?.handlers ?? [:]
                    conflict = contents.hasConflict(excluding:owned) || hasExternalConflict(definition)
                    missing = contents.missing(owned)
                    if contents.disabled { issues.append(IslandText.t("Agent 已禁用 Hook","Hooks disabled by host")) }
                } else if let record {
                    for file in record.files {
                        try checkPath(file.url,definition:definition)
                        guard let bytes = try IntegrationFiles.read(file.url,limit:maxConfig) else {
                            missing = record.events
                            break
                        }
                        if let block = file.block {
                            if bytes.range(of:block) == nil { missing = record.events; break }
                        } else if file.kind == .registeredEditor {
                            let installer = EditorInstaller(editor:definition,paths:paths,injectedCLI:editorCLI)
                            if installer.normalized(bytes,url:file.url) != file.installedHash {
                                issues.append(IslandText.t("扩展已被编辑，保留现有内容","Edited extension preserved"))
                            }
                        } else if IntegrationFiles.fingerprint(bytes) != file.installedHash {
                            issues.append(IslandText.t("插件已被编辑，保留现有内容","Edited plugin preserved"))
                        }
                    }
                }
            } catch { issues.append(error.localizedDescription) }
        }
        if detected && definition.format == .editor {
            let installer = EditorInstaller(editor:definition,paths:paths,injectedCLI:editorCLI)
            if installer.useCLI && installer.executable == nil {
                issues.append(IslandText.t("未找到编辑器命令行工具","Editor CLI not found"))
            }
        }
        if !missing.isEmpty { issues.append(IslandText.t("已移除的 Hook","Removed hooks") + " · " + missing.joined(separator:", ")) }
        return HookStatus(id:definition.id,agent:definition.agent,name:definition.name,detected:detected,installed:record != nil,
                          interactive:record?.observeOnly == false && definition.canApprove,
                          conflict:conflict,manual:definition.format == .manual,isEditor:definition.format == .editor,
                          isCustom:definition.isCustom,issues:issues,events:record?.events ?? definition.events,
                          missingEvents:missing,path:path,canApprove:definition.canApprove,pluginActivated:record?.pluginActivated == true)
    }
}

/// Poll only the small Island registry while automatic setup is disabled.
/// Background discovery never repairs events that the user has removed.
public final class HookAutomation: @unchecked Sendable {
    private let manager: HookManager
    private let queue = DispatchQueue(label:"app.island.hooks.discovery",qos:.utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    public init(manager: HookManager) { self.manager = manager }
    deinit { stop() }
    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue:queue)
        source.setEventHandler { [weak self] in try? self?.manager.configureNewAgents() }
        source.schedule(deadline:.now() + .seconds(5),repeating:.seconds(120),leeway:.seconds(15))
        timer = source
        source.activate()
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        timer?.cancel()
        timer = nil
    }
}
