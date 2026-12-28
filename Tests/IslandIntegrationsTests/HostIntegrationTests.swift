import Foundation
import XCTest
@testable import IslandIntegrations

final class HostIntegrationTests: XCTestCase {
    func testVSCodeRegistersAndUnregistersInIsolatedProfile() throws {
        let binary = URL(fileURLWithPath:"/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code")
        guard FileManager.default.isExecutableFile(atPath:binary.path) else { throw XCTSkip("VS Code is not installed.") }
        let profile = try TemporaryProfile()
        let manager = HookManager(home:profile.home,helperURL:URL(fileURLWithPath:"/usr/bin/true"),editorCLI:binary)
        let target = try XCTUnwrap(HookCatalog.all.first(where: { $0.id == "vscode" }))
        let installer = EditorInstaller(editor:target,paths:IntegrationPaths(home:profile.home),injectedCLI:binary)
        XCTAssertFalse(try installer.registered())
        try manager.install("vscode")
        XCTAssertTrue(try installer.registered())
        XCTAssertEqual(manager.statuses().first(where: { $0.id == "vscode" })?.issues,[])
        try manager.remove("vscode")
        XCTAssertFalse(try installer.registered())
        XCTAssertFalse(FileManager.default.fileExists(atPath:target.url(profile.home).path))
    }

    func testCodexTrustRoundTripInIndependentHome() throws {
        let fm = FileManager.default
        let candidates = [fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path,
                          "/opt/homebrew/bin/codex","/usr/local/bin/codex","/Applications/Codex.app/Contents/Resources/codex"]
        guard let binary = candidates.first(where:{ fm.isExecutableFile(atPath:$0) }) else { throw XCTSkip("Codex CLI is not installed.") }
        let profile = try TemporaryProfile()
        let manager = HookManager(home:profile.home,helperURL:URL(fileURLWithPath:"/usr/bin/true"),
                                  codexCLI:URL(fileURLWithPath:binary))
        let config = profile.home.appendingPathComponent(".codex/hooks.json")
        let initial = Data(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/usr/bin/true --foreign"}]}]}}"#.utf8)
        try IntegrationFiles.write(initial,to:config,replacing:nil)
        try manager.install("codex")
        let review = try manager.reviewCodexHooks("codex")
        XCTAssertFalse(review.pending.isEmpty)
        XCTAssertEqual(review.items.count,review.pending.count)
        XCTAssertTrue(review.items.allSatisfy { $0.command.contains(".island/bin/island") })
        try manager.authorizeCodexHooks(review)
        XCTAssertTrue(try manager.reviewCodexHooks("codex").pending.isEmpty)
        let toml = profile.home.appendingPathComponent(".codex/config.toml")
        let written = try String(contentsOf:toml)
        XCTAssertFalse(written.contains(":stop:0:0"))
        try manager.remove("codex")
        XCTAssertEqual(try Data(contentsOf:config),initial)
        let after = (try? String(contentsOf:toml)) ?? ""
        XCTAssertFalse(after.contains("trusted_hash"))
    }

    func testGeneratedScriptsHaveValidSyntax() throws {
        let profile = try TemporaryProfile()
        let paths = IntegrationPaths(home:profile.home)
        let candidates = ["/opt/homebrew/bin/node","/usr/local/bin/node","/usr/bin/node"]
        let node = candidates.first { FileManager.default.isExecutableFile(atPath:$0) }
        guard let node else { throw XCTSkip("Node is not available.") }
        for entry in HookCatalog.all where [.amp,.opencode,.editor,.openclaw,.dsh,.pi,.hermes].contains(entry.format) {
            let files = try PluginFiles.render(entry,paths:paths,observeOnly:false)
            for file in files {
                let ext = file.url.pathExtension
                if ["js","ts","mjs"].contains(ext) {
                    let url = profile.home.appendingPathComponent(entry.id + ".mjs")
                    try IntegrationFiles.write(file.data,to:url,replacing:nil)
                    _ = try LocalProgram.run(URL(fileURLWithPath:node),arguments:["--check",url.path],paths:paths)
                } else if ext == "py", FileManager.default.isExecutableFile(atPath:"/usr/bin/python3") {
                    let url = profile.home.appendingPathComponent("hermes.py")
                    try IntegrationFiles.write(file.data,to:url,replacing:nil)
                    _ = try LocalProgram.run(URL(fileURLWithPath:"/usr/bin/python3"),arguments:["-I","-m","py_compile",url.path],paths:paths)
                }
            }
        }
    }

    func testCustomManifestEditingIsReversible() throws {
        let profile = try TemporaryProfile()
        let paths = IntegrationPaths(home:profile.home)
        let data = Data(AgentManifestFile.example.utf8)
        try AgentManifestFile.write(data,named:"demo-agent",previous:nil,paths:paths)
        XCTAssertEqual(AgentManifestFile.list(paths).first?.events,3)
        XCTAssertThrowsError(try AgentManifestFile.write(data,named:"codex",previous:nil,paths:paths))
        XCTAssertThrowsError(try AgentManifestFile.write(data,named:"../../bad",previous:nil,paths:paths))
        XCTAssertThrowsError(try AgentManifestFile.write(Data("{}".utf8),named:"demo-agent",previous:nil,paths:paths))
        try AgentManifestFile.write(nil,named:"demo-agent",previous:data,paths:paths)
        XCTAssertTrue(AgentManifestFile.list(paths).isEmpty)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath:paths.root.appendingPathComponent("backups").path).isEmpty)
    }
}
