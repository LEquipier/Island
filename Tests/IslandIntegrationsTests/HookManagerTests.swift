import Foundation
import IslandCore
import XCTest
@testable import IslandIntegrations

final class HookManagerTests: XCTestCase {
    private func manager(_ profile: TemporaryProfile) throws -> HookManager {
        let source = profile.home.appendingPathComponent("test helper's copy")
        try IntegrationFiles.write(Data("#!/bin/sh\nprintf '{}\\n'\n".utf8),to:source,replacing:nil,mode:0o700)
        return HookManager(home:profile.home,helperURL:source)
    }

    private func json(_ url: URL) throws -> HookJSON {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:url)) as? HookJSON)
    }

    func testPredictableCatalogAndInstallationCycle() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let catalog = service.statuses()
        XCTAssertEqual(Set(catalog.map(\.id)).count,catalog.count)
        XCTAssertTrue(catalog.allSatisfy { !$0.detected && !$0.installed })
        XCTAssertFalse(service.automatic)
        try service.prepareHelper()
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath:service.helperURL.path))
        for target in catalog where !target.manual {
            try service.install(target.id)
        }
        let installed = service.statuses()
        let expected = catalog.filter { !$0.manual }.count
        XCTAssertEqual(installed.filter(\.installed).count,expected)
        XCTAssertTrue(installed.allSatisfy { $0.issues.isEmpty })
        XCTAssertEqual(installed.filter { $0.isEditor && $0.installed }.count,8)
        try service.removeAll()
        XCTAssertTrue(service.statuses().allSatisfy { !$0.installed })
        for row in installed where row.installed {
            XCTAssertFalse(FileManager.default.fileExists(atPath:row.path.path),row.id)
        }
    }

    func testExactRestorePreservesOtherSettingsAndMode() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let path = profile.home.appendingPathComponent(".claude/settings.json")
        let original = Data(#"{"statusLine":{"type":"command","command":"my-existing-tool"},"hooks":{"Stop":[{"hooks":[{"command":"custom","type":"command"}]}]},"alwaysThinkingEnabled":true}"#.utf8)
        try IntegrationFiles.write(original,to:path,replacing:nil,mode:0o640)
        try service.install("claude")
        let first = try Data(contentsOf:path)
        XCTAssertEqual(try json(path).dict("statusLine").text("command"),"my-existing-tool")
        XCTAssertEqual((try json(path).dict("hooks")["Stop"] as? [Any])?.count,2)
        try service.repair("claude")
        XCTAssertEqual(try Data(contentsOf:path),first)
        try service.remove("claude")
        XCTAssertEqual(try Data(contentsOf:path),original)
        var info = stat()
        XCTAssertEqual(lstat(path.path,&info),0)
        XCTAssertEqual(info.st_mode & 0o777,0o640)
        let backup = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:profile.root.appendingPathComponent("backups"),includingPropertiesForKeys:nil).first)
        XCTAssertEqual(lstat(backup.path,&info),0)
        XCTAssertEqual(info.st_mode & 0o777,0o600)
        XCTAssertEqual(try Data(contentsOf:backup),original)
    }

    func testInstallAndRemoveAcrossUnrelatedChanges() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let path = profile.home.appendingPathComponent(".codex/hooks.json")
        try service.install("codex")
        var object = try json(path)
        var hooks = object.dict("hooks")
        var entries = try XCTUnwrap(hooks["Stop"] as? [HookJSON])
        var list = try XCTUnwrap(entries[0]["hooks"] as? [HookJSON])
        list.append(["command":"my-other-command","type":"command"])
        entries[0]["hooks"] = list
        hooks["Stop"] = entries
        object["hooks"] = hooks
        object["another"] = ["keep":true]
        try IntegrationFiles.json(object).write(to:path)
        try service.remove("codex")
        let result = try json(path)
        let groups = try XCTUnwrap(result.dict("hooks")["Stop"] as? [HookJSON])
        let handlers = try XCTUnwrap(groups.first?["hooks"] as? [HookJSON])
        XCTAssertEqual(handlers.count,1)
        XCTAssertEqual(handlers.first?.text("command"),"my-other-command")
        XCTAssertTrue(result.dict("another").boolean("keep"))
    }

    func testRespawningDoesNotRestoreRemovedHooks() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let path = profile.home.appendingPathComponent(".claude/settings.json")
        try IntegrationFiles.write(Data("{}".utf8),to:path,replacing:nil)
        try service.configureNewAgents()
        XCTAssertEqual(try Data(contentsOf:path),Data("{}".utf8))
        try service.setAutomatic(true)
        try service.configureNewAgents()
        var values = try json(path)
        var hooks = values.dict("hooks")
        XCTAssertNotNil(hooks.removeValue(forKey:"SessionStart"))
        values["hooks"] = hooks
        try IntegrationFiles.json(values).write(to:path)
        try service.configureNewAgents()
        XCTAssertNil(try json(path).dict("hooks")["SessionStart"])
        XCTAssertEqual(service.statuses().first(where: { $0.id == "claude" })?.missingEvents,["SessionStart"])
        try service.repair("claude")
        XCTAssertNotNil(try json(path).dict("hooks")["SessionStart"])
        try service.remove("claude")
        try service.configureNewAgents()
        XCTAssertFalse(service.statuses().first(where: { $0.id == "claude" })?.installed ?? true)
    }

    func testConflictDoesNotStealPrompts() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let path = profile.home.appendingPathComponent(".codex/hooks.json")
        let original = Data(#"{"hooks":{"PermissionRequest":[{"hooks":[{"type":"command","command":"other-ui"}]}]}}"#.utf8)
        try IntegrationFiles.write(original,to:path,replacing:nil)
        XCTAssertTrue(service.statuses().first(where: { $0.id == "codex" })?.conflict == true)
        XCTAssertThrowsError(try service.install("codex"))
        try service.setAutomatic(true)
        try service.configureNewAgents()
        XCTAssertEqual(try Data(contentsOf:path),original)
        try service.install("codex",observeOnly:true)
        let installed = try json(path)
        let groups = try XCTUnwrap(installed.dict("hooks")["PermissionRequest"] as? [HookJSON])
        let added = try XCTUnwrap(groups.last?["hooks"] as? [HookJSON])
        XCTAssertTrue(added.first?.text("command").contains("--observe-only") == true)
        try service.remove("codex")
        XCTAssertEqual(try Data(contentsOf:path),original)
    }

    func testCustomWrapperIsNotOverwritten() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let path = profile.home.appendingPathComponent(".claude/settings.json")
        let original = Data(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"ISLAND_CUSTOM_HOOK=1 my-script"}]}]}}"#.utf8)
        try IntegrationFiles.write(original,to:path,replacing:nil)
        try service.install("claude")
        XCTAssertEqual((try json(path).dict("hooks")["Stop"] as? [HookJSON])?.count,1)
        try service.remove("claude")
        XCTAssertEqual(try Data(contentsOf:path),original)
    }

    func testMalformedConfigAndSymlinkAreUntouched() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let path = profile.home.appendingPathComponent(".claude/settings.json")
        let original = Data("{ malformed".utf8)
        try IntegrationFiles.write(original,to:path,replacing:nil)
        XCTAssertThrowsError(try service.install("claude"))
        XCTAssertEqual(try Data(contentsOf:path),original)
        let target = profile.home.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:true)
        try FileManager.default.createSymbolicLink(at:profile.home.appendingPathComponent(".cursor"),withDestinationURL:target)
        XCTAssertThrowsError(try service.install("cursor"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:target.path).isEmpty)
    }

    func testSingleProfileInstallNeverExpandsOnRepair() throws {
        let temp = try TemporaryProfile()
        let manager = try manager(temp)
        let profiles = temp.home.appendingPathComponent(".dsh/profiles")
        for name in ["headless","acp","desktop","dsh-tui"] {
            let base = profiles.appendingPathComponent(name)
            for file in ["cordis.yml","cordis.patch.yml"] {
                try IntegrationFiles.write(Data("[]\n".utf8),to:base.appendingPathComponent(file),replacing:nil)
            }
        }
        XCTAssertThrowsError(try manager.installDSH(profile:"../"))
        try manager.installDSH(profile:"desktop")
        try manager.repair("dsh")
        XCTAssertThrowsError(try manager.installDSH(profile:"acp"))
        let check = try String(contentsOf:profiles.appendingPathComponent("desktop/cordis.patch.yml"))
        XCTAssertTrue(check.contains("island-session-events"))
        for name in ["headless","acp","dsh-tui"] {
            XCTAssertEqual(try String(contentsOf:profiles.appendingPathComponent(name+"/cordis.patch.yml")),"[]\n")
        }
        try manager.remove("dsh")
        XCTAssertEqual(try String(contentsOf:profiles.appendingPathComponent("desktop/cordis.patch.yml")),"[]\n")
    }

    func testDSHEmptySequenceAndOtherProfilesRemainValid() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let base = profile.home.appendingPathComponent(".dsh/profiles")
        let records = ["headless":"# saved by the host\n[]\n", "acp":"- insert:\n    - id: foreign\n      name: other-module\n"]
        for (name, content) in records {
            let folder = base.appendingPathComponent(name)
            try IntegrationFiles.write(Data("[]".utf8),to:folder.appendingPathComponent("cordis.yml"),replacing:nil)
            try IntegrationFiles.write(Data(content.utf8),to:folder.appendingPathComponent("cordis.patch.yml"),replacing:nil)
        }
        try service.install("dsh")
        try service.repair("dsh")
        for name in records.keys {
            let file = base.appendingPathComponent(name + "/cordis.patch.yml")
            let output = try String(contentsOf:file)
            XCTAssertFalse(output.contains("[]"))
            XCTAssertEqual(output.components(separatedBy:"id: island-session-events").count,2)
            if name == "acp" { XCTAssertTrue(output.contains("id: foreign")) }
        }
        try service.remove("dsh")
        for (name, content) in records {
            XCTAssertEqual(try String(contentsOf:base.appendingPathComponent(name + "/cordis.patch.yml")),content)
        }
    }

    func testDSHInvalidPatchDoesNotInstallPartialPlugin() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let patch = profile.home.appendingPathComponent(".dsh/cordis.patch.yml")
        let original = Data("arbitrary: value\n".utf8)
        try IntegrationFiles.write(original,to:patch,replacing:nil)
        XCTAssertThrowsError(try service.install("dsh"))
        XCTAssertEqual(try Data(contentsOf:patch),original)
        XCTAssertFalse(FileManager.default.fileExists(atPath:profile.root.appendingPathComponent("plugins/dsh/island.mjs").path))
    }

    func testEditedPluginIsPreserved() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let path = profile.home.appendingPathComponent(".config/opencode/plugins/island.js")
        try service.install("opencode")
        let edited = Data("// my custom plugin\n".utf8)
        try edited.write(to:path)
        XCTAssertThrowsError(try service.repair("opencode"))
        XCTAssertThrowsError(try service.remove("opencode"))
        XCTAssertEqual(try Data(contentsOf:path),edited)
    }

    func testCustomConfigurationAndEscapedPath() throws {
        let profile = try TemporaryProfile()
        let folder = profile.home.appendingPathComponent("Charlie's Agent")
        try IntegrationFiles.ownedDirectory(folder)
        let service = try manager(profile)
        let id = try service.addConfiguration("claude",directory:folder)
        XCTAssertThrowsError(try service.addConfiguration("claude",directory:folder))
        try service.install(id)
        XCTAssertTrue(FileManager.default.fileExists(atPath:folder.appendingPathComponent("settings.json").path))
        try service.forgetConfiguration(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath:folder.appendingPathComponent("settings.json").path))
        XCTAssertEqual(IntegrationFiles.quote("a'b"),"'a'\\''b'")
    }

    func testTOMLChangedFilesKeepLaterUserEdits() throws {
        let profile = try TemporaryProfile()
        let service = try manager(profile)
        let path = profile.home.appendingPathComponent(".kimi-code/config.toml")
        let original = Data("debug = false\n".utf8)
        try IntegrationFiles.write(original,to:path,replacing:nil)
        try service.install("kimicode")
        let changed = try Data(contentsOf:path) + Data("\n[other]\nenabled = true\n".utf8)
        try changed.write(to:path)
        try service.remove("kimicode")
        XCTAssertEqual(try String(contentsOf:path),"debug = false\n\n[other]\nenabled = true\n")
    }

    func testTemplatesArePortable() throws {
        let result = IslandCommand.run(arguments:["hooks","templates"],stdin:Data())
        XCTAssertEqual(result.status,0)
        XCTAssertFalse(result.output.contains("/Users/"))
        XCTAssertFalse(result.output.contains("__ISLAND_BUILD_PROFILE__"))
        let templates = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String:HookJSON])
        XCTAssertGreaterThanOrEqual(templates.count,30)
        XCTAssertTrue(templates.values.allSatisfy { IntegrationFiles.text($0).contains("__ISLAND_HELPER__") })
        XCTAssertEqual(templates["codex"]?.dict("handlers").dict("PermissionRequest").text("command"),"'__ISLAND_HELPER__' --source codex --event PermissionRequest")
    }

    func testGhosttyTitleAndTerminalEnvironment() throws {
        var e = IslandEvent(agent:"codex",sessionID:"abcD-123",phase:.working,cwd:"/tmp/tests",prompt:"test\u{1b}\u{7}\u{202e}")
        XCTAssertEqual(GhosttyTitle.text(event:e,format:"projectAndPrompt"),"tests · test [I-abcD-123]")
        e.prompt = "AUTH_TOKEN=not-to-display"
        XCTAssertEqual(GhosttyTitle.text(event:e,format:"prompt"),"tests [I-abcD-123]")
        e.sessionID = "malformed]"
        XCTAssertNil(GhosttyTitle.text(event:e,format:"prompt"))
        let hints = TerminalHints.capture(["TERM_PROGRAM":"ghostty","TMUX_PANE":"%2","TMUX":"/tmp/m,12,3",
                                          "ORCA_AGENT_SESSION_ID":"A-1","SECRET":"hide","KITTY_LISTEN_ON":"tcp:bad",
                                          "WEZTERM_UNIX_SOCKET":"/tmp/wez","REX_BLOCK":"b-1","REX_WINDOW":"w:89",
                                          "REX_SESSION":"--invalid","REX_TOKEN":"hide"])
        XCTAssertEqual(hints["tmuxPane"],"%2")
        XCTAssertEqual(hints["tmux_socket"],"/tmp/m")
        XCTAssertEqual(hints["orca_session_id"],"A-1")
        XCTAssertEqual(hints["wezterm_unix_socket"],"/tmp/wez")
        XCTAssertEqual(hints["rex_block"],"b-1")
        XCTAssertEqual(hints["rex_window"],"w:89")
        XCTAssertNil(hints["rex_session"])
        XCTAssertNil(hints["rex_token"])
        XCTAssertNil(hints["kitty_listen_on"])
        XCTAssertFalse(hints.values.contains("hide"))
    }
}
