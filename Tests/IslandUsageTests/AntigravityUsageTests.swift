import Foundation
import XCTest
@testable import IslandUsage

final class AntigravityUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let fixture = #"""
    {"status":"SUCCESS","command":{"name":"usage","data":{
      "email":"hidden@example.invalid","account_id":"fixture-account","groups":[
        {"name":"Gemini Models","buckets":[
          {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.21,"reset_time":"2030-01-01T00:00:00Z"},
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.65,"reset_in_seconds":1250}
        ]},
        {"name":"Claude and GPT models","buckets":[
          {"id":"3p-weekly","window":"weekly","remaining_fraction":0.05,"reset_time":"2030-02-01T00:00:00.125Z"},
          {"id":"3p-5h","window":"5h","disabled":true,"remaining_fraction":0}
        ]}
      ],
      "buckets":[
        {"id":"3p-5h","remaining_fraction":0},
        {"id":"gemini-weekly","remaining_fraction":0}
      ]
    }}}
    """#

    func testOfficialGroupedQuotaKeepsAllActiveWindowsAndAnonymousDates() throws {
        let raw = Data(fixture.utf8)
        let reading = try AntigravityUsage.decode(raw, now: now)
        XCTAssertEqual(reading.provider, "agy")
        XCTAssertEqual(reading.name, "Antigravity")
        XCTAssertEqual(reading.origin, "agy-cli")
        XCTAssertEqual(reading.account, "")
        XCTAssertEqual(reading.updatedAt, now)
        XCTAssertEqual(reading.windows.map(\.label), ["Gemini 5h", "Gemini 7d", "Claude & GPT 7d"])
        XCTAssertEqual(reading.windows.map(\.durationMinutes), [300, 10_080, 10_080])
        XCTAssertEqual(reading.windows.map(\.usedPercent), [35, 79, 95])
        XCTAssertEqual(reading.windows.map(\.observedAt), [now, now, now])
        XCTAssertEqual(reading.windows[0].resetsAt, now.addingTimeInterval(1250))
        XCTAssertEqual(reading.windows[1].resetsAt, Dates.iso8601("2030-01-01T00:00:00Z"))
        XCTAssertEqual(reading.windows[2].resetsAt, Dates.iso8601("2030-02-01T00:00:00.125Z"))
        XCTAssertEqual(reading.visibleQuota(at: now.addingTimeInterval(1250))?.windows.map(\.label),
                       ["Gemini 7d", "Claude & GPT 7d"])
        let output = try AntigravityUsage.sanitizedJSON(raw, now: now)
        XCTAssertEqual(try JSONDecoder().decode(UsageReading.self, from: output), reading)
        for privateValue in ["hidden@", "example.invalid", "fixture-account", "3p-weekly", "Gemini Models"] {
            XCTAssertFalse(String(decoding: output, as: UTF8.self).contains(privateValue))
        }
    }

    func testUnknownLabelsAndMalformedOrPastBucketsAreNotExposed() throws {
        let json = #"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
        {"name":"secret@example.invalid","buckets":[
          {"id":"private@example.invalid","window":"hidden@example.invalid","remaining_fraction":"0.5"},
          {"id":"3p-weekly","remaining_fraction":0,"reset_time":"2025-01-01T00:00:00Z"},
          {"id":"3p-5h","remaining_fraction":0.999},
          {"id":"gemini-5h","remaining_fraction":4},
          {"id":"gemini-weekly","remaining_fraction":false}]}]}}}
        """#
        let output = try AntigravityUsage.sanitizedJSON(Data(json.utf8), now: now)
        XCTAssertFalse(String(decoding: output, as: UTF8.self).contains("example.invalid"))
        let reading = try JSONDecoder().decode(UsageReading.self, from: output)
        XCTAssertEqual(reading.windows.count, 2)
        XCTAssertEqual(reading.windows[0].label, "Claude & GPT 5h")
        XCTAssertEqual(reading.windows[0].usedPercent, 0.1, accuracy: 0.000001)
        for invalid in ["{}", "null", fixture.replacingOccurrences(of: "SUCCESS", with: "FAILURE"),
                        fixture.replacingOccurrences(of: "usage", with: "login")] {
            XCTAssertThrowsError(try AntigravityUsage.decode(Data(invalid.utf8), now: now))
        }
        XCTAssertThrowsError(try AntigravityUsage.decode(Data(repeating: 32, count: 1_048_577), now: now))
    }

    func testFirstSampleIsSilentAndOnlyRealCrossingsAlert() throws {
        let first = try AntigravityUsage.decode(Data(fixture.utf8), now: now)
        let next = try AntigravityUsage.decode(Data(fixture.replacingOccurrences(of: "0.21", with: "0.20").utf8),
                                                now: now.addingTimeInterval(60))
        var book = UsageAlertBook()
        XCTAssertTrue(book.evaluate(first, preferences: .init(), at: now,
                                    baseline: AntigravityUsage.needsBaseline(first, previous: nil)).isEmpty)
        let newAlerts = book.evaluate(next, preferences: .init(), at: next.updatedAt,
                                      baseline: AntigravityUsage.needsBaseline(next, previous: first))
        XCTAssertEqual(newAlerts.map(\.windowLabel), ["Gemini 7d"])
        XCTAssertEqual(newAlerts.first?.percent, 80)
        XCTAssertTrue(book.evaluate(next, preferences: .init(), at: next.updatedAt).isEmpty)
        var other = first
        other.account = "another"
        XCTAssertTrue(AntigravityUsage.needsBaseline(next, previous: other))
        other = first
        other.origin = "orca"
        XCTAssertTrue(AntigravityUsage.needsBaseline(next, previous: other))
        other = first
        other.windows.removeLast()
        XCTAssertTrue(AntigravityUsage.needsBaseline(next, previous: other))
    }

    func testSuccessfulAndFallbackSamplesStaySeparate() throws {
        let cli = try AntigravityUsage.decode(Data(fixture.utf8), now: now)
        var desktop = UsageReading(provider: "agy", name: "Antigravity",
                                   windows: [.init(label: "Gemini 5h", usedPercent: 88, durationMinutes: 300)],
                                   updatedAt: now.addingTimeInterval(10))
        desktop.origin = "orca"
        func resolve(failed: Bool, preferences: UsagePreferences = .init()) -> [UsageReading] {
            QuotaInventory.resolve(stored: [cli], desktop: [desktop], preferences: preferences, agyFailed: failed,
                                   now: now.addingTimeInterval(20))
        }
        XCTAssertEqual(resolve(failed: false), [cli])
        XCTAssertEqual(resolve(failed: true), [desktop])
        var configured = UsagePreferences()
        configured.sources = [UsageSource(kind: .antigravityCLI, name: "Configured", refreshMinutes: 0)]
        XCTAssertTrue(resolve(failed: false, preferences: configured).isEmpty)
        desktop.account = "Separate"
        XCTAssertEqual(Set(resolve(failed: false)), Set([desktop, cli]))
    }

    @MainActor func testSourceAddedAfterManualRequestSupersedesFallback() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "AntigravitySwitchTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        let executable = home.appendingPathComponent(".local/bin/agy")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = "#!/bin/sh\nprintf 'called' > \"$HOME/invoked\"\nexit 1\n"
        XCTAssertTrue(FileManager.default.createFile(atPath: executable.path, contents: Data(script.utf8),
                                                     attributes: [.posixPermissions: 0o700]))
        let center = UsageCenter(root: home.appendingPathComponent(".island"), home: home, defaults: defaults)
        center.preferences.soundsEnabled = false
        center.preferences.barkEnabled = false
        center.preferences.localCodexRefresh = false
        center.start()
        defer { center.stop() }
        center.requestLocalAntigravity()
        let pending = try XCTUnwrap(center.sourceTasks["agy"])
        center.preferences.sources = [UsageSource(kind: .antigravityCLI, name: "New source", refreshMinutes: 0)]
        await pending.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("invoked").path))
        XCTAssertNil(center.latest("agy"))
        XCTAssertNil(center.lastError["agy"])
        XCTAssertFalse(center.networkBusy.contains("agy"))
        XCTAssertNil(center.sourceTasks["agy"])
    }

    @MainActor func testManualFallbackUsesOnlySelectedLocalBinaryAndRetainsLastGoodReading() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "AntigravityUsageTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        let center = UsageCenter(root: home.appendingPathComponent(".island"), home: home, defaults: defaults)
        center.preferences.soundsEnabled = false
        center.preferences.barkEnabled = false
        center.preferences.localCodexRefresh = false
        center.start()
        defer { center.stop() }
        center.requestLocalAntigravity()
        XCTAssertNil(center.sourceTasks["agy"])
        XCTAssertNil(center.lastError["agy"])
        let executable = home.appendingPathComponent(".local/bin/agy")
        let marker = home.appendingPathComponent("invoked")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        [ "$#" = 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 7
        printf 'called\\n' >> "$HOME/invoked"
        cat <<'FIXTURE'
        \(fixture)
        FIXTURE
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: executable.path)
        XCTAssertNil(AntigravityQuotaCLI.localExecutable(in: home))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        center.refreshNetwork(force: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        center.preferences.disabledProviders.insert("agy")
        center.requestLocalAntigravity()
        XCTAssertNil(center.sourceTasks["agy"])
        center.preferences.disabledProviders.remove("agy")
        var custom = UsageSource(kind: .antigravityCLI, name: "Configured", refreshMinutes: 0)
        custom.enabled = false
        center.preferences.sources = [custom]
        center.requestLocalAntigravity()
        XCTAssertNil(center.sourceTasks["agy"])
        center.preferences.sources = []
        center.requestLocalAntigravity()
        center.requestLocalAntigravity()
        let pending = try XCTUnwrap(center.sourceTasks["agy"])
        await pending.value
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "called\n")
        let valid = try XCTUnwrap(center.readings.first { $0.provider == "agy" })
        XCTAssertEqual(valid.windows.count, 3)
        XCTAssertNil(center.lastError["agy"])
        XCTAssertFalse(center.networkBusy.contains("agy"))
        try Data("#!/bin/sh\nprintf '%s' '{}'\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        center.requestLocalAntigravity()
        let failure = try XCTUnwrap(center.sourceTasks["agy"])
        await failure.value
        XCTAssertEqual(center.lastError["agy"], .invalid)
        XCTAssertEqual(center.latest("agy"), valid)
        XCTAssertTrue(center.sourceTasks.isEmpty)
    }
}
