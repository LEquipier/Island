import Foundation
import IslandCore

/// Use host CLIs for registration. A raw folder under extensions/ may be
/// ignored when the editor already has a profile inventory.
struct LocalProgram {
    static func environment(_ paths: IntegrationPaths) -> [String:String] {
        let isolated = paths.home.path != FileManager.default.homeDirectoryForCurrentUser.path
        let tmp = isolated ? paths.root.appendingPathComponent("tmp") : FileManager.default.temporaryDirectory
        var env = [
            "HOME":paths.home.path, "TMPDIR":tmp.path, "LANG":"en_US.UTF-8",
            "PATH":"/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:\(paths.home.path)/.local/bin",
            "XDG_CONFIG_HOME":paths.home.appendingPathComponent(".config").path,
            "XDG_CACHE_HOME":paths.home.appendingPathComponent(".cache").path
        ]
        if isolated { env["VSCODE_PORTABLE"] = paths.root.appendingPathComponent("editor-sandbox/portable").path }
        return env
    }

    static func run(_ executable: URL, arguments: [String], paths: IntegrationPaths, cwd: URL? = nil,
                    timeLimit: Double = 30, additionalEnvironment: [String:String] = [:]) throws -> String {
        let folder = paths.root.appendingPathComponent("tmp")
        try IntegrationFiles.ownedDirectory(folder,requirePrivate:true)
        let url = folder.appendingPathComponent(UUID().uuidString)
        try IntegrationFiles.write(Data(),to:url,replacing:nil)
        defer { try? FileManager.default.removeItem(at:url) }
        let output = try FileHandle(forWritingTo:url)
        defer { try? output.close() }
        let task = Process()
        task.executableURL = executable
        task.arguments = arguments
        task.environment = environment(paths).merging(additionalEnvironment) { _, new in new }
        task.currentDirectoryURL = cwd ?? folder
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value:0)
        task.terminationHandler = { _ in done.signal() }
        try task.run()
        if done.wait(timeout:.now() + timeLimit) == .timedOut {
            if task.isRunning { task.terminate() }
            throw IntegrationError.timedOut
        }
        guard task.terminationStatus == 0 else {
            throw IntegrationError.invalid(executable.lastPathComponent + " · " + String(task.terminationStatus))
        }
        return String(decoding:try IntegrationFiles.read(url) ?? Data(),as:UTF8.self)
    }
}

struct EditorInstaller {
    let editor: HookDefinition
    let paths: IntegrationPaths
    let injectedCLI: URL?
    private var isolated: Bool { paths.home.path != FileManager.default.homeDirectoryForCurrentUser.path }
    var useCLI: Bool { !isolated || injectedCLI != nil }
    var executable: URL? {
        if isolated { return injectedCLI }
        let bins = ["vscode":["code"], "vscode-insiders":["code-insiders","code"], "cursor-editor":["cursor","code"],
                    "antigravity-editor":["antigravity-ide","antigravity"],"windsurf":["windsurf"],
                    "trae-editor":["trae"],"trae-cn-editor":["trae-cn","trae"],"vscode-oss":["codium"]]
        for app in editor.apps {
            for location in ["/Applications", paths.home.appendingPathComponent("Applications").path] {
                for binary in bins[editor.id] ?? [] {
                    let url = URL(fileURLWithPath:location).appendingPathComponent("\(app).app/Contents/Resources/app/bin/\(binary)")
                    if FileManager.default.isExecutableFile(atPath:url.path) { return url }
                }
            }
        }
        return nil
    }

    func cli(_ args: [String]) throws -> String {
        guard let executable else {
            throw IntegrationError.invalid(IslandText.t("未找到编辑器命令行工具","Editor CLI not found"))
        }
        var options = ["--disable-telemetry","--extensions-dir",editor.folderURL(paths.home).appendingPathComponent("extensions").path]
        if isolated { options += ["--user-data-dir",paths.root.appendingPathComponent("editor-sandbox/" + editor.id).path] }
        return try LocalProgram.run(executable,arguments:options + args,paths:paths)
    }

    func registered() throws -> Bool {
        let list = try cli(["--list-extensions"])
        return list.split(whereSeparator:\.isNewline).contains { $0.lowercased() == "island.terminal-focus" }
    }

    func normalized(_ data: Data, url: URL) -> String {
        if url.lastPathComponent == "package.json", var json = try? JSONSerialization.jsonObject(with:data) as? HookJSON {
            json.removeValue(forKey:"__metadata")
            if let encoded = try? IntegrationFiles.json(json,pretty:true) { return IntegrationFiles.fingerprint(encoded) }
        }
        return IntegrationFiles.fingerprint(data)
    }

    func installChange(_ outputs: [PluginFiles.File], existing: HookInstallation?) throws -> (HookChange,[OwnedHookFile]) {
        let entries = try outputs.map { item -> OwnedHookFile in
            if let data = try IntegrationFiles.read(item.url) {
                guard let managed = existing?.files.first(where: { $0.url.path == item.url.path }),
                      normalized(data,url:item.url) == managed.installedHash else { throw IntegrationError.changed(item.url.path) }
            }
            return OwnedHookFile(kind:.registeredEditor,url:item.url,installedHash:normalized(item.data,url:item.url),
                                 originalHash:nil,originalMode:0o600,backup:nil)
        }
        if existing == nil, try registered() { throw IntegrationError.changed(editor.name) }
        let change = HookChange(editor.url(paths.home)) { rollback in
            if rollback {
                if existing == nil { try unregister(entries) }
            } else { try register(outputs,entries:entries) }
        }
        return (change,entries)
    }

    func removeChange(_ entries: [OwnedHookFile]) throws -> HookChange {
        let outputs = try PluginFiles.render(editor,paths:paths,observeOnly:true)
        for file in entries {
            guard outputs.contains(where: { $0.url.path == file.url.path }) else { throw IntegrationError.unsafePath(file.url.path) }
            if let data = try IntegrationFiles.read(file.url),
               normalized(data,url:file.url) != file.installedHash { throw IntegrationError.changed(file.url.path) }
        }
        return HookChange(editor.url(paths.home)) { rollback in
            if rollback { try register(outputs,entries:entries) }
            else { try unregister(entries) }
        }
    }

    private func register(_ outputs: [PluginFiles.File], entries: [OwnedHookFile]) throws {
        let folder = paths.root.appendingPathComponent("tmp/vsix-" + UUID().uuidString)
        try IntegrationFiles.ownedDirectory(folder,requirePrivate:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        for item in outputs {
            try IntegrationFiles.write(item.data,to:folder.appendingPathComponent("extension/" + item.url.lastPathComponent),replacing:nil)
        }
        try IntegrationFiles.write(Data(Self.types.utf8),to:folder.appendingPathComponent("[Content_Types].xml"),replacing:nil)
        try IntegrationFiles.write(Data(Self.manifest.utf8),to:folder.appendingPathComponent("extension.vsixmanifest"),replacing:nil)
        let vsix = folder.appendingPathComponent("island.terminal-focus.vsix")
        _ = try LocalProgram.run(URL(fileURLWithPath:"/usr/bin/zip"),
            arguments:["-q","-X",vsix.path,"[Content_Types].xml","extension.vsixmanifest","extension/extension.js","extension/package.json"],
            paths:paths,cwd:folder)
        _ = try cli(["--install-extension",vsix.path,"--force"])
        guard try registered() else { throw IntegrationError.invalid(editor.name) }
        for file in entries {
            guard let content = try IntegrationFiles.read(file.url), normalized(content,url:file.url) == file.installedHash else {
                throw IntegrationError.changed(file.url.path)
            }
        }
    }

    private func unregister(_ entries: [OwnedHookFile]) throws {
        if try registered() {
            _ = try cli(["--uninstall-extension","island.terminal-focus"])
            guard try !registered() else { throw IntegrationError.invalid(editor.name) }
        }
        // Some versions defer deleting files until the next launch.
        for file in entries {
            if let bytes = try IntegrationFiles.read(file.url), normalized(bytes,url:file.url) == file.installedHash {
                try IntegrationFiles.delete(file.url,matching:bytes)
            }
        }
        // rmdir succeeds only when no user-created files remain.
        let directory = editor.url(paths.home).deletingLastPathComponent()
        _ = rmdir(directory.path)
    }

    private static let types = """
    <?xml version="1.0" encoding="utf-8"?>
    <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
      <Default Extension="json" ContentType="application/json"/>
      <Default Extension="js" ContentType="application/javascript"/>
      <Default Extension="vsixmanifest" ContentType="text/xml"/>
    </Types>
    """
    private static let manifest = """
    <?xml version="1.0" encoding="utf-8"?>
    <PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">
      <Metadata>
        <Identity Language="en-US" Id="terminal-focus" Version="1.0.0" Publisher="island"/>
        <DisplayName>Island Terminal Focus</DisplayName>
        <Description>Jump from Island to a terminal.</Description>
        <Properties><Property Id="Microsoft.VisualStudio.Code.Engine" Value="^1.80.0"/></Properties>
      </Metadata>
      <Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation>
      <Dependencies/>
      <Assets><Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/></Assets>
    </PackageManifest>
    """
}
