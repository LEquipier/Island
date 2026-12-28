import XCTest
import Foundation
import IslandCore
@testable import IslandMonitor

final class NavigationTests: XCTestCase {
    func testCustomRuleEscapesEveryVariableAndPreservesRawIdentity() throws {
        let fixture = try MonitorFixture()
        let file = try fixture.path(".island/integrations/acme.json")
        let rule = """
            {"displayName":"Acme","bundleIdentifier":"org.example.term","jumpRule":{"method":"urlScheme","template":"acme://focus?session={session_id}&raw={raw_session_id}&dir={cwd}&tty={tty}&pid={pid}&bundle={bundle_id}&pane={tmux_pane}&extra={ext.thread_id}&unknown={missing}"},"eventMap":{"Finished":"Stop"}}
            """
        try Data(rule.utf8).write(to:file)
        let loaded = JumpRule.load(root:fixture.root)
        XCTAssertEqual(loaded.count,1)
        let event = IslandEvent(agent:"acme",sessionID:"s-1",phase:.working,cwd:"/tmp/空 格+&a=2/#",
                                metadata:["jump_session_id":"acme-s-1","raw_session_id":"s-1","tty":"/dev/ttys019","pid":"5000","tmuxPane":"%37","ext.thread_id":"f&escape=YES#frag"])
        let url = try XCTUnwrap(loaded.first?.url(for:event))
        let components = try XCTUnwrap(URLComponents(url:url,resolvingAgainstBaseURL:false))
        let items = Dictionary(uniqueKeysWithValues:(components.queryItems ?? []).map{($0.name,$0.value ?? "")})
        XCTAssertNil(components.fragment)
        XCTAssertEqual(items.count,9)
        XCTAssertEqual(items["session"],"acme-s-1")
        XCTAssertEqual(items["raw"],"s-1")
        XCTAssertEqual(items["dir"],event.cwd)
        XCTAssertEqual(items["tty"],event.metadata["tty"])
        XCTAssertEqual(items["pane"],"%37")
        XCTAssertEqual(items["extra"],"f&escape=YES#frag")
        XCTAssertEqual(items["unknown"],"")
        XCTAssertNil(items["escape"])
        XCTAssertEqual(try String(contentsOf:file, encoding:.utf8),rule)
    }

    func testUnsafeRulesAndTemplatesIgnored() throws {
        let fixture = try MonitorFixture()
        let invalid = ["file:///tmp/example", "https://example.test", "javascript://open?e={session_id}",
                       "term://focus?x={bad", "ssh://example.test", "term://user:pass@host/target", "{ext.host}://focus",
                       "term://focus?x={ext.INVALID}", "term://focus?x=hello world"]
        for template in invalid { XCTAssertFalse(JumpRule.validTemplate(template),template) }
        let target = try fixture.path(".island/integrations/dangerous.json")
        try Data(#"{"bundleIdentifier":"demo.app","jumpRule":{"method":"urlScheme","template":"local://focus"}}"#.utf8).write(to:target)
        try FileManager.default.setAttributes([.posixPermissions:0o666],ofItemAtPath:target.path)
        XCTAssertTrue(JumpRule.load(root:fixture.root).isEmpty)
        let link = try fixture.path(".island/integrations/link.json")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:target)
        XCTAssertTrue(JumpRule.load(root:fixture.root).isEmpty)
    }

    func testRuleCreationDoesNotOverwrite() throws {
        let fx = try MonitorFixture()
        let rule = try JumpRule.create(root:fx.root,name:"Demo",bundle:"demo.Term",template:"demo://focus?id={session_id}")
        let initial = try Data(contentsOf:rule.file)
        XCTAssertThrowsError(try JumpRule.create(root:fx.root,name:"Demo",bundle:"demo.Term",template:"demo://focus?cwd={cwd}"))
        XCTAssertEqual(try Data(contentsOf:rule.file),initial)
        XCTAssertEqual(JumpRule.load(root:fx.root).first,rule)
    }

    func testTmuxChoosesExactWindowAndClientOnly() throws {
        let views = "%40|$1|@2|/dev/ttys007|0|0|dev\n%41|$1|@6|/dev/ttys008|1|1|dev\n%42|$2|@3|/dev/ttys009|1|1|other"
        let clients = "/dev/ttys011|$1|1234\n/dev/ttys012|$2|4321"
        var event = IslandEvent(agent:"codex",sessionID:"demo",phase:.working,
                                metadata:["tmuxPane":"%40","tty":"/dev/ttys007","tmuxSession":"dev"])
        let match = try XCTUnwrap(TmuxTarget.select(event:event,panes:views,clients:clients))
        XCTAssertEqual(match.window,"@2")
        XCTAssertEqual(match.clientTTY,"/dev/ttys011")
        XCTAssertFalse(match.active)
        XCTAssertFalse(match.needsSwitch)
        event.metadata["tmux_client_tty"] = "/dev/ttys012"
        XCTAssertEqual(TmuxTarget.select(event:event,panes:views,clients:clients)?.needsSwitch,true)
        event.metadata["tty"] = "/dev/ttys008"
        XCTAssertNil(TmuxTarget.select(event:event,panes:views,clients:clients))
        event.metadata["tmuxPane"] = "%41"
        event.metadata["tmux_client_tty"] = nil
        XCTAssertNil(TmuxTarget.select(event:event,panes:views,clients:clients + "\n/dev/ttys013|$1|2120"))
        XCTAssertTrue(try XCTUnwrap(TmuxTarget.select(event:event,panes:views,clients:clients)).active)
        event.metadata["tmuxPane"] = "%1; invalid"
        XCTAssertNil(TmuxTarget.select(event:event,panes:views,clients:clients))
    }

    func testHostMappingAndValidatedLinks() throws {
        let id = UUID().uuidString
        var event = IslandEvent(agent:"codex",sessionID:id,phase:.working)
        XCTAssertNil(JumpHost.bundle(for:event))
        XCTAssertEqual(JumpHost.bundle(for:event,preferCodexApp:true), JumpHost.codex)
        XCTAssertEqual(JumpHost.existingLink(for:event,bundle:JumpHost.codex)?.absoluteString,"codex://threads/"+id)
        event.metadata["terminal"] = "Apple_Terminal"
        XCTAssertEqual(JumpHost.bundle(for:event,preferCodexApp:true),JumpHost.terminal)
        event.metadata["hostBundleID"] = JumpHost.orca
        XCTAssertEqual(JumpHost.bundle(for:event),JumpHost.orca)
        event.sessionID = "new?path=evil"
        XCTAssertNil(JumpHost.existingLink(for:event,bundle:JumpHost.codex))
        event.metadata["warp_terminal_session_id"] = id
        XCTAssertEqual(JumpHost.existingLink(for:event,bundle:JumpHost.warp)?.absoluteString,"warp://session/" + id.replacingOccurrences(of:"-",with:"").lowercased())
        event.metadata["otty_pane_id"] = "p_fixture"
        XCTAssertEqual(JumpHost.existingLink(for:event,bundle:JumpHost.otty)?.absoluteString,"otty://pane/p_fixture")
        event.metadata["otty_pane_id"] = "current"
        XCTAssertNil(JumpHost.existingLink(for:event,bundle:JumpHost.otty))
        XCTAssertEqual(JumpHost.marker(for:"project-abcdefghijkl"),"[I-efghijkl]")
        XCTAssertNil(JumpHost.marker(for:"<bad>"))
    }

    func testEditorLinkRequiresCompanionExtension() throws {
        let fixture = try MonitorFixture()
        let event = IslandEvent(agent:"codex",sessionID:"abcd",phase:.working,cwd:"/tmp/A+B",
                                metadata:["tty":"/dev/ttys005", "pid":"1234"])
        XCTAssertNil(JumpHost.editorURL(for:event,bundle:JumpHost.cursor,home:fixture.home))
        let manifest = try fixture.path(".cursor/extensions/island.terminal-focus-1.0.0/package.json")
        try Data("{}".utf8).write(to:manifest)
        let url = try XCTUnwrap(JumpHost.editorURL(for:event,bundle:JumpHost.cursor,home:fixture.home))
        XCTAssertEqual(url.host,"island.terminal-focus")
        XCTAssertEqual(url.scheme,"cursor")
        XCTAssertEqual(url.path,"/jump")
        XCTAssertTrue(url.absoluteString.contains("cwd=%2Ftmp%2FA%2BB"))
    }

    func testAccessibilityTitleMatchingRejectsAmbiguousSubstrings() {
        let id = UUID().uuidString
        let event = IslandEvent(agent:"codex",sessionID:id,phase:.working,cwd:"/tmp/Project",
                                title:"Profile Crash",metadata:["orca_tab_id":"some-tab-token"])
        let hints = NavigationHints(event:event,bundle:JumpHost.orca)
        XCTAssertGreaterThan(hints.score(identifier:"some-tab-token",labels:[]),100)
        XCTAssertGreaterThan(hints.score(identifier:"",labels:["Profile Crash"]),0)
        XCTAssertEqual(hints.score(identifier:"",labels:["Copy Profile Crash details"]),0)
        XCTAssertEqual(hints.score(identifier:"",labels:["Profile Crash 2"]),0)
        XCTAssertTrue(hints.workspaceMatches("main.swift — Project — Visual Studio Code"))
        XCTAssertFalse(hints.workspaceMatches("main.swift — Project 2 — Visual Studio Code"))
        XCTAssertFalse(TerminalNavigation.isTTY("/dev/ttys001;echo"))
        XCTAssertTrue(TerminalNavigation.isTTY("/dev/ttys001"))
    }

    func testSSHHintsAreNeverInterpretedAsLocalProcessIdentity() throws {
        var event = IslandEvent(agent:"codex",sessionID:"remote-x:actual",phase:.working,cwd:"/remote",
                                metadata:["source":"ssh","remote":"demo","tty":"/dev/ttys111","pid":"1234",
                                          "tmuxPane":"%1","hostBundleID":JumpHost.terminal,"url":"https://example.test"])
        XCTAssertNil(SessionJumper.localTarget(event))
        event.metadata["localHostBundleID"] = JumpHost.iterm
        event.metadata["localTTY"] = "/dev/ttys222"
        let local = try XCTUnwrap(SessionJumper.localTarget(event))
        XCTAssertEqual(local.metadata["hostBundleID"],JumpHost.iterm)
        XCTAssertEqual(local.metadata["tty"],"/dev/ttys222")
        XCTAssertNil(local.metadata["pid"])
        XCTAssertNil(local.metadata["tmuxPane"])
        XCTAssertNil(local.metadata["url"])
        XCTAssertEqual(local.cwd,"")
    }
}
