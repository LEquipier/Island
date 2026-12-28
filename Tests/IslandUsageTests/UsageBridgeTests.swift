import Foundation
import XCTest
@testable import IslandUsage

final class UsageBridgeTests: XCTestCase {
    func testAcceptedWindowsBalancesAndErrors() throws {
        let now = Date(timeIntervalSince1970: 1_782_815_400)
        let sample = #"{"account":"team","plan":"Work","windows":[{"label":"5h","used_percent":31.4,"amount":{"used":"160","limit":"1000","unit":"credits"},"resets_at":"2026-08-01T01:30:30.123Z"}],"balances":[{"value":"0","unit":"credits"},{"value":"12.00000001","currency":"USD","limit":"50.00"}],"ttl_seconds":900}"#
        let item = try UsagePayload.parse(Data(sample.utf8), source: "custom.studio", now: now)
        let reading = try XCTUnwrap(item.reading)
        XCTAssertEqual(reading.validUntil, now.addingTimeInterval(900))
        XCTAssertEqual(reading.account, "team")
        XCTAssertEqual(reading.windows.first?.durationMinutes, 300)
        XCTAssertEqual(reading.windows.first?.percent(remaining: true), 69)
        XCTAssertEqual(reading.windows.first?.amount?.value, 160)
        XCTAssertEqual(reading.balance?.value, Decimal(string: "12.00000001"))
        XCTAssertEqual(try UsagePayload.parse(Data(#"{"error":{"kind":"network"}}"#.utf8), source: "custom.studio").failure, .network)
    }

    func testRejectInvalidReadings() throws {
        let bad = [
            #"[]"#, #"{}"#, #"{"x":true}"#, #"{"balances":null}"#,
            #"{"error":{"kind":"network"},"windows":[]}"#,
            #"{"error":{"kind":"timeout"}}"#,
            #"{"windows":[{"label":"5h","used_percent":101}]}"#,
            #"{"windows":[{"label":"5h","used_percent":false}]}"#,
            #"{"windows":[{"label":"5h","used_percent":"5"}]}"#,
            #"{"windows":[{"label":"5h","used_percent":5,"resets_at":"2026-05-26T12:00:00"}]}"#,
            #"{"windows":[{"label":"5h","used_percent":5,"resets_at":null}]}"#,
            #"{"windows":[{"label":"5h","used_percent":0.2,"extra":0}]}"#,
            #"{"windows":[{"label":"5h","used_percent":1,"used_percent":2}]}"#,
            #"{"windows":[{"label":"5h","used_percent":1,"\u0075sed_percent":2}]}"#,
            #"{"windows":[{"label":"5h","used_percent":1}],"ttl_seconds":299}"#,
            #"{"windows":[{"label":"5h","used_percent":1}],"ttl_seconds":300.0}"#,
            #"{"balances":[{"currency":"USD","value":4.2}]}"#,
            #"{"balances":[{"currency":"usd","value":"2"}]}"#,
            #"{"balances":[{"unit":"credits","currency":"USD","value":"2"}]}"#,
            #"{"balances":[{"unit":"credits","value":"2.000000000"}]}"#,
            #"{"balances":[{"unit":"credits","value":"1e5"}]}"#,
            #"{"balances":[{"unit":"credits","value":"2"}],}"#
        ]
        for input in bad {
            XCTAssertThrowsError(try UsagePayload.parse(Data(input.utf8), source: "custom.test"), input)
        }
        XCTAssertThrowsError(try UsagePayload.parse(Data(repeating: 32, count: 16_385), source: "custom.test"))
    }

    func testBridgeLifecycleUsesExclusiveAppLockAndManifest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UsageFiles(root)
        let sample = Data(#"{"balances":[{"value":"12.00","currency":"USD"}]}"#.utf8)
        let args = ["usage", "push", "--source", "custom.test"]
        func receipt(_ args: [String]) -> String {
            UsageBridge.handle(arguments: args, stdin: sample, root: root).output
        }
        XCTAssertTrue(receipt(args + ["--validate"]).contains("validated"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertTrue(receipt(args).contains("unavailable"))
        try store.prepare()
        let lock = try XCTUnwrap(store.takeLock(create: true))
        defer { close(lock) }
        XCTAssertTrue(store.isRunning)
        try store.write(UsageManifest(allowed: [:]), "manifest.json")
        XCTAssertTrue(receipt(args).contains("unregistered"))
        try store.write(UsageManifest(allowed: ["custom.test": false]), "manifest.json")
        XCTAssertTrue(receipt(args).contains("disabled"))
        try store.write(UsageManifest(allowed: ["custom.test": true]), "manifest.json")
        XCTAssertTrue(receipt(args).contains("accepted"))
        XCTAssertEqual(store.drain().first?.reading?.balances.first?.value, 12)
        XCTAssertTrue(store.drain().isEmpty)
    }

    func testStatusLineOnlyPersistsWhitelistedFields() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = UsageFiles(root)
        try store.prepare()
        let payload = Data(#"{"session_name":"never-store-this","rate_limits":{"five_hour":{"used_percentage":43.5,"resets_at":1738425600}}}"#.utf8)
        let result = UsageBridge.handle(arguments: ["usage", "claude-statusline"], stdin: payload, root: root)
        XCTAssertEqual(result.output, "")
        let item = try XCTUnwrap(store.drain().first)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(item), as: UTF8.self).contains("never-store-this"))
        XCTAssertEqual(item.reading?.windows.first?.usedPercent, 43.5)
    }
}
