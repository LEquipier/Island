import Foundation
import IslandCore
import XCTest
@testable import IslandMonitor

final class NavigationParityTests: XCTestCase {
    func testCursorDesktopConversationUsesTheAgentLinkInsteadOfSelectingATerminal() throws {
        let fixture = try MonitorFixture()
        let id = UUID().uuidString
        let log = try fixture.path(".cursor/projects/example/agent-transcripts/\(id)/\(id).jsonl")
        try fixture.lines([["role": "user", "message": ["content": "Example"]]]).write(to: log)
        try Data("{}".utf8).write(to: fixture.path(".cursor/extensions/island.terminal-focus-1.0.0/package.json"))
        var scanner = fixture.scanner()
        var event = try XCTUnwrap(scanner.poll().first)
        XCTAssertEqual(event.metadata["cursorAgentID"], id)
        XCTAssertEqual(JumpHost.bundle(for: event), JumpHost.cursor)
        XCTAssertEqual(JumpHost.existingLink(for: event, bundle: JumpHost.cursor)?.absoluteString,
                       "cursor://anysphere.cursor-deeplink/agent?id=" + id)
        event.cwd = "/tmp/workspace"
        XCTAssertNil(JumpHost.editorURL(for: event, bundle: JumpHost.cursor, home: fixture.home))
        event.metadata["tty"] = "/dev/ttys011"
        XCTAssertNil(JumpHost.existingLink(for: event, bundle: JumpHost.cursor))
        XCTAssertNotNil(JumpHost.editorURL(for: event, bundle: JumpHost.cursor, home: fixture.home))
    }

    func testCursorNeverGuessesADesktopConversationFromUntrustedIDs() {
        let id = UUID().uuidString
        var event = IslandEvent(agent: "cursor", sessionID: id, phase: .working)
        XCTAssertNil(JumpHost.existingLink(for: event, bundle: JumpHost.cursor))
        for metadata in [["conversationID": id + "&extra=1"], ["source": "localRelay", "cursorAgentID": id],
                         ["source": "ssh", "conversation_id": id], ["conversationID": id, "parentID": "another"],
                         ["cursorAgentID": id, "remote": "host"], ["conversationID": id, "tmuxPane": "%3"]] {
            event.metadata = metadata
            XCTAssertNil(JumpHost.existingLink(for: event, bundle: JumpHost.cursor))
        }
        event.metadata = ["conversationID": id]
        XCTAssertNotNil(JumpHost.existingLink(for: event, bundle: JumpHost.cursor))
        event.agent = "codex"
        XCTAssertNil(JumpHost.existingLink(for: event, bundle: JumpHost.cursor))
    }

    func testWarpVariantsRespectPreviousSettingsAndRejectMalformedIDs() throws {
        let fixture = try MonitorFixture()
        let file = try fixture.path(".island/jump-settings.json")
        try Data(#"{"automation":false}"#.utf8).write(to: file)
        var preferences = JumpPreferences.load(root: fixture.root)
        XCTAssertTrue(preferences.warpTabs)
        XCTAssertFalse(preferences.automation)
        let id = UUID().uuidString
        var event = IslandEvent(agent: "codex", sessionID: "example", phase: .working,
                                metadata: ["warp_session_id": id])
        XCTAssertEqual(JumpHost.bundle(for: event), JumpHost.warp)
        for (bundle, scheme) in [(JumpHost.warp, "warp"), ("dev.warp.Warp-Preview", "warppreview"),
                                 ("dev.warp.Warp-Oss", "warposs")] {
            let link = try XCTUnwrap(JumpHost.existingLink(for: event, bundle: bundle))
            XCTAssertEqual(link.scheme, scheme)
            XCTAssertEqual(link.path, "/" + id.lowercased().replacingOccurrences(of: "-", with: ""))
            XCTAssertNil(JumpHost.existingLink(for: event, bundle: bundle, warpTabs: false))
        }
        preferences.warpTabs = false
        try JumpPreferences.save(preferences, root: fixture.root, file: "jump-settings.json")
        XCTAssertEqual(JumpPreferences.load(root: fixture.root), preferences)
        event.metadata["warp_session_id"] = id.replacingOccurrences(of: "-", with: "--")
        XCTAssertNil(JumpHost.existingLink(for: event, bundle: JumpHost.warp))
    }

    func testAlternatePaneIdentifiersResolveHostsAndSelectStrongForegroundChecks() {
        for (key, value, bundle) in [
            ("kittyWindowID", "7", JumpHost.kitty), ("weztermPane", "9", JumpHost.wezterm),
            ("ghosttySurfaceID", UUID().uuidString, JumpHost.ghostty), ("orcaTerminalHandle", "demo", JumpHost.orca),
            ("cmuxSurfaceID", "surface:4", JumpHost.cmux)
        ] {
            let event = IslandEvent(agent: "codex", sessionID: "sample", phase: .working, metadata: [key: value])
            XCTAssertEqual(JumpHost.bundle(for: event), bundle)
        }
        let terminal = IslandEvent(agent: "codex", sessionID: "demo", phase: .completed,
                                   metadata: ["tty": "/dev/ttys003"])
        XCTAssertTrue(TerminalNavigation.hasNativeFocusCheck(terminal, bundle: JumpHost.terminal))
        XCTAssertTrue(TerminalNavigation.hasNativeFocusCheck(terminal, bundle: JumpHost.iterm))
        XCTAssertFalse(TerminalNavigation.hasNativeFocusCheck(terminal, bundle: JumpHost.orca))
        let browser = IslandEvent(agent: "claude", sessionID: "demo", phase: .question,
                                  metadata: ["browser_url": "https://example.test/chat/123"])
        XCTAssertTrue(TerminalNavigation.hasNativeFocusCheck(browser, bundle: JumpHost.safari))
    }

    func testDispatchIsDistinctFromVerifiedSelectionAndFailure() {
        let sent = JumpResult.dispatched("Editor", route: "editor")
        XCTAssertTrue(sent.success)
        XCTAssertFalse(sent.exact)
        XCTAssertFalse(sent.message.isEmpty)
        XCTAssertEqual(sent.route, "editor")
        XCTAssertTrue(JumpResult.targeted("automation").exact)
        XCTAssertFalse(JumpResult.unavailable.success)
    }
}

final class KittyConfigurationTests: XCTestCase {
    private func fixture(_ text: String = "") throws -> KittyJumpConfiguration {
        // Short, private temporary path to fit the macOS UNIX-domain socket limit.
        let home = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? manager.removeItem(at: home) }
        let config = KittyJumpConfiguration(home: home)
        for directory in [".config", ".config/kitty", ".island"] {
            try manager.createDirectory(at: home.appendingPathComponent(directory), withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        }
        try Data(text.utf8).write(to: config.file)
        return config
    }

    func testConfigurationNeedsConfirmationAndUndoRestoresExactContents() throws {
        let original = "# listen_on none\r\nfont_size 13"
        let config = try fixture(original)
        let preview = config.status()
        guard case .available = preview else { return XCTFail("A safe configuration should be eligible") }
        XCTAssertThrowsError(try config.apply(preview, confirmed: false))
        XCTAssertEqual(try Data(contentsOf: config.file), Data(original.utf8))
        try config.apply(preview, confirmed: true)
        let changed = try String(contentsOf: config.file, encoding: .utf8)
        XCTAssertTrue(changed.hasPrefix(original))
        XCTAssertTrue(changed.contains("allow_remote_control socket-only"))
        XCTAssertTrue(changed.contains("listen_on unix:${HOME}/.island/kitty-{kitty_pid}.sock"))
        XCTAssertFalse(changed.contains("tcp:"))
        XCTAssertThrowsError(try config.apply(preview, confirmed: true))
        let undo = config.status()
        guard case .managed = undo else { return XCTFail("Missing managed suffix") }
        try config.apply(undo, confirmed: true)
        XCTAssertEqual(try Data(contentsOf: config.file), Data(original.utf8))
    }

    func testConflictsIncludesAndMidReviewChangesAreNeverOverwritten() throws {
        let config = try fixture()
        let preview = config.status()
        guard case .available = preview else { return XCTFail("Expected empty configuration") }
        for existing in ["allow_remote_control no", "  listen_on unix:/existing", "remote_control_password restricted",
                         "include another.conf", "globinclude *.conf", "envinclude KITTY_*", "geninclude generate"] {
            try Data(existing.utf8).write(to: config.file)
            XCTAssertEqual(config.status(), .manual)
            XCTAssertThrowsError(try config.apply(config.status(), confirmed: true))
            XCTAssertEqual(try Data(contentsOf: config.file), Data(existing.utf8))
        }
        try Data("font_size 15".utf8).write(to: config.file)
        XCTAssertThrowsError(try config.apply(preview, confirmed: true))
        try config.apply(config.status(), confirmed: true)
        let undo = config.status()
        var modified = try Data(contentsOf: config.file)
        modified.append(Data("\nfont_size 18".utf8))
        try modified.write(to: config.file)
        XCTAssertEqual(config.status(), .manual)
        XCTAssertThrowsError(try config.apply(undo, confirmed: true))
        XCTAssertEqual(try Data(contentsOf: config.file), modified)
    }

    func testInsecureSocketDirectoryAndLinkedConfigurationsAreRejected() throws {
        let config = try fixture("font_size 12")
        let manager = FileManager.default
        let sockets = config.home.appendingPathComponent(".island")
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sockets.path)
        XCTAssertEqual(config.status(), .manual)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sockets.path)
        let linked = config.home.appendingPathComponent("linked")
        try manager.linkItem(at: config.file, to: linked)
        XCTAssertEqual(config.status(), .manual)
        try manager.removeItem(at: config.file)
        try manager.createSymbolicLink(at: config.file, withDestinationURL: linked)
        XCTAssertEqual(config.status(), .unavailable)
        XCTAssertThrowsError(try config.apply(config.status(), confirmed: true))
        XCTAssertEqual(try String(contentsOf: linked, encoding: .utf8), "font_size 12")
    }
}
