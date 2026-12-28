import Foundation
import XCTest
import IslandCore
@testable import IslandUsage

final class ProviderTests: XCTestCase {
    private func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("island test '" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testRelayAndBillingAdaptersUseDocumentedUnits() throws {
        var source = UsageSource(kind: .relay, name: "Studio", server: "http://127.0.0.1:8080/v1", userID: "1")
        XCTAssertNoThrow(try RemoteUsage.validate(source))
        let relay = try RemoteUsage.relay(["success": true, "data": ["quota": 6_000_000, "used_quota": 19_000_000]], source: source)
        XCTAssertEqual(relay.balance?.value, 12)
        XCTAssertEqual(relay.balance?.limit, 50)
        source.server = "https://user:pass@invalid.example/"
        XCTAssertThrowsError(try RemoteUsage.validate(source))
        source.server = "http://invalid.example/"
        XCTAssertThrowsError(try RemoteUsage.validate(source))
        source.server = "http://localhost:5173/"
        source.refreshMinutes = 1441
        XCTAssertThrowsError(try RemoteUsage.validate(source))
        let deepseek = try RemoteUsage.deepseek(["balance_infos": [
            ["currency":"CNY", "total_balance":"0.00"], ["currency":"USD", "total_balance":"3.40"]
        ]], source: source)
        XCTAssertEqual(deepseek.balance?.value, 3.4)
        XCTAssertEqual(deepseek.balance?.unit, "USD")
        source.userID = "org-test"
        let devin = try RemoteUsage.devin(daily: ["total_acus": 60], limits: ["items": [
            ["org_ids":["org-test"], "status":"active", "cycle_acu_limit":100, "temporary_cycle_acu_limit":150] as [String:Any]
        ]], end: 1_835_900_000, source: source)
        XCTAssertEqual(devin.windows.first?.usedPercent, 40)
        XCTAssertEqual(devin.windows.first?.amount?.limit, 150)
        XCTAssertThrowsError(try RemoteUsage.devin(daily: ["total_acus": 60], limits: [:], end: 1_835_900_000, source: source))
    }

    func testCodexRPCWithIsolatedStandInAndAccountGuard() throws {
        let home = try fixture()
        let tool = home.appendingPathComponent("codex")
        let stub = #"""
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"id":1'*) echo '{"id":1,"result":{"userAgent":"fixture"}}' ;;
            *'"id":2'*) echo '{"id":2,"result":{"account":{"type":"chatgpt","email":"test@example.invalid","planType":"plus"}}}' ;;
            *'"id":3'*) echo '{"id":3,"result":{"rateLimits":{"primary":{"usedPercent":96,"windowDurationMins":10080}},"rateLimitResetCredits":{"availableCount":2,"credits":[{"id":"test-credit","resetType":"codexRateLimits","status":"available","expiresAt":2100000000}]}}}' ;;
            *'"id":4'*) echo '{"id":4,"result":{"outcome":"reset"}}' ;;
            *'"id":5'*) echo '{"id":5,"result":{"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":10080}},"rateLimitResetCredits":{"availableCount":1,"credits":[]}}}' ;;
          esac
        done
        """#
        XCTAssertTrue(FileManager.default.createFile(atPath: tool.path, contents: Data(stub.utf8), attributes: [.posixPermissions: 0o700]))
        let client = CodexQuota(home: home, testExecutable: tool)
        let result = try client.query()
        XCTAssertEqual(result.reading.resetCards?.count, 2)
        XCTAssertEqual(result.reading.resetCards?.earliestExpiry, Date(timeIntervalSince1970: 2100000000))
        XCTAssertFalse(result.reading.account.contains("example"))
        var prefs = UsagePreferences()
        XCTAssertFalse(CodexQuota.eligible(result, preferences: prefs, now: Date()))
        prefs.localCodexRefresh = true
        prefs.codexResetAutoUse = true
        XCTAssertFalse(CodexQuota.eligible(result, preferences: prefs, now: Date()))
        prefs.codexResetAuthorizedID = result.fingerprint
        XCTAssertTrue(CodexQuota.eligible(result, preferences: prefs, now: Date()))
        XCTAssertThrowsError(try client.query(redeem: .init(account: "someone-else", creditID: "test-credit", key: "fixture")))
        let updated = try client.query(redeem: .init(account: result.fingerprint, creditID: "test-credit", key: "fixture"), automatic: prefs)
        XCTAssertEqual(updated.lastRedemption, "reset")
        XCTAssertEqual(updated.reading.resetCards?.count, 1)
        XCTAssertEqual(updated.reading.windows.first?.usedPercent, 0)
        XCTAssertFalse(CodexQuota.eligible(updated, preferences: prefs, now: Date()))
    }

    func testClaudeStatusLinePreservesExistingCommandAndOtherChanges() throws {
        let home = try fixture()
        let config = home.appendingPathComponent(".claude/settings.json")
        let root = home.appendingPathComponent("test root")
        let helper = home.appendingPathComponent("island")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let initial = #"{"existing":true,"statusLine":{"type":"command","command":"cat","padding":5}}"#
        try Data(initial.utf8).write(to: config)
        XCTAssertTrue(FileManager.default.createFile(atPath: helper.path, contents: Data("#!/bin/sh\ncat >/dev/null\n".utf8), attributes: [.posixPermissions: 0o700]))
        let bridge = ClaudeUsageBridge(home: home, root: root, helper: helper)
        XCTAssertEqual(bridge.status, .ready)
        try bridge.install()
        try bridge.install()
        XCTAssertEqual(bridge.status, .connected)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String:Any])
        let line = try XCTUnwrap(object["statusLine"] as? [String:Any])
        let command = try XCTUnwrap(line["command"] as? String)
        XCTAssertEqual(command.components(separatedBy: "usage claude-statusline").count, 2)
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", command]
        let input = Pipe()
        let output = Pipe()
        shell.standardInput = input
        shell.standardOutput = output
        try shell.run()
        input.fileHandleForWriting.write(Data("{\"mock\":true}\n".utf8))
        try input.fileHandleForWriting.close()
        shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0)
        XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "{\"mock\":true}\n")
        object["later"] = 27
        try JSONSerialization.data(withJSONObject: object).write(to: config)
        try bridge.remove()
        let restored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String:Any])
        XCTAssertEqual((restored["statusLine"] as? [String:Any])?["command"] as? String, "cat")
        XCTAssertEqual((restored["statusLine"] as? [String:Any])?["padding"] as? Int, 5)
        XCTAssertEqual(restored["later"] as? Int, 27)
        try bridge.install()
        try Data(initial.utf8).write(to: config)
        XCTAssertEqual(bridge.status, .changed)
        XCTAssertThrowsError(try bridge.remove())
        XCTAssertEqual(try Data(contentsOf: config), Data(initial.utf8))
    }

    func testCESPDirectoryAndArchiveNoPlayback() throws {
        let home = try fixture()
        let directory = home.appendingPathComponent("tiny")
        let audio = directory.appendingPathComponent("sounds/done.wav")
        let manifest = directory.appendingPathComponent("openpeon.json")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        let source = #"{"name":"tiny","display_name":"Fixture","categories":{"task.complete":{"sounds":[{"file":"sounds/done.wav","label":"Done"}]}}}"#
        try Data(source.utf8).write(to: manifest)
        let data = PixelSound.data(for: .taskComplete)
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
        try data.write(to: audio)
        let library = SoundLibrary(root: home.appendingPathComponent("test-root"))
        let custom = try library.addFile(audio)
        XCTAssertEqual(library.assets().first?.id, custom.id)
        try library.remove(custom)
        XCTAssertTrue(library.assets().isEmpty)
        let first = try library.importPack(directory)
        XCTAssertEqual(first.title, "Fixture")
        XCTAssertEqual(first.sounds["task.complete"]?.first?.label, "Done")
        try library.remove(first)
        XCTAssertTrue(library.packs().isEmpty)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = home
        zip.arguments = ["-r", "-q", "fixture.zip", "tiny"]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        XCTAssertEqual(try library.importPack(home.appendingPathComponent("fixture.zip")).id, "tiny")
        let traversal = source.replacingOccurrences(of: "sounds/done.wav", with: "sounds/../../secret.wav")
        try Data(traversal.utf8).write(to: manifest)
        XCTAssertThrowsError(try library.importPack(directory))
    }

    @MainActor func testCenterScriptAndRemoteQuotasEndToEnd() async throws {
        let home = try fixture()
        let root = home.appendingPathComponent(".island")
        let name = "local.island.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let center = UsageCenter(root: root, home: home, defaults: defaults)
        center.preferences.soundsEnabled = false
        center.preferences.localCodexRefresh = false
        center.preferences.barkEnabled = false
        let source = UsageSource(name: "Fixture")
        center.preferences.sources = [source]
        center.start()
        defer { center.stop() }
        let result = UsageBridge.handle(arguments: ["usage", "push", "--source", source.id],
                                        stdin: Data(#"{"windows":[{"label":"5h","used_percent":32}]}"#.utf8), root: root)
        XCTAssertEqual(result.status, 0)
        center.refresh()
        XCTAssertEqual(center.readings.first?.name, "Fixture")
        XCTAssertEqual(center.preferredReading?.summary(), "32%")
        center.ingestUsage(.init(agent: "codex", sessionID: "remote", phase: .working, metadata: [
            "remote": "lab-host", "usageJSON": #"{"primary":{"used_percent":66,"window_minutes":10080}}"#]))
        center.setActiveAgent("codex", account: "lab-host")
        XCTAssertEqual(center.preferredReading?.account, "lab-host")
        XCTAssertEqual(center.preferredReading?.summary(), "66%")
        center.preferences.bindings["codex"] = source.id
        XCTAssertEqual(center.preferredReading?.summary(), "32%")
        center.preferences.sources[0].enabled = false
        XCTAssertFalse(center.readings.contains { $0.provider == source.id })
        XCTAssertEqual(center.preferredReading?.summary(), "66%")
    }
}
